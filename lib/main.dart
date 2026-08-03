import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'bms_assembler.dart';
import 'bms_parser.dart';
import 'ha_discovery.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializeService();
  runApp(const MyApp());
}

/// Khởi tạo Background Service chạy ngầm
Future<void> initializeService() async {
  final service = FlutterBackgroundService();

  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      autoStart: false,
      isForegroundMode: true,
      notificationChannelId: 'jk_bms_gateway_channel',
      initialNotificationTitle: 'JK-BMS BLE Gateway',
      initialNotificationContent: 'Đang khởi động service chạy ngầm...',
      foregroundServiceTypes: [AndroidForegroundType.specialUse],
    ),
    iosConfiguration: IosConfiguration(
      autoStart: false,
      onForeground: onStart,
      onBackground: onIosBackground,
    ),
  );
}

@pragma('vm:entry-point')
Future<bool> onIosBackground(ServiceInstance service) async {
  return true;
}

@pragma('vm:entry-point')
void onStart(ServiceInstance service) async {
  if (service is AndroidServiceInstance) {
    service.on('setAsForeground').listen((event) {
      service.setAsForegroundService();
    });

    service.on('setAsBackground').listen((event) {
      service.setAsBackgroundService();
    });
  }

  service.on('stopService').listen((event) {
    service.stopSelf();
  });

  // Load cấu hình lưu trong SharedPreferences
  final prefs = await SharedPreferences.getInstance();
  final String bmsMac = prefs.getString('bms_mac') ?? '';
  final String mqttHost = prefs.getString('mqtt_host') ?? '';
  final int mqttPort = prefs.getInt('mqtt_port') ?? 1883;
  final String mqttUser = prefs.getString('mqtt_user') ?? '';
  final String mqttPass = prefs.getString('mqtt_pass') ?? '';
  final int updateInterval = prefs.getInt('update_interval') ?? 5;
  final bool is32S = prefs.getBool('is_32s') ?? false;

  if (bmsMac.isEmpty || mqttHost.isEmpty) {
    service.playNotification(
      title: 'JK-BMS BLE Gateway',
      content: 'Chưa cấu hình địa chỉ MAC hoặc MQTT Broker!',
    );
    return;
  }

  service.playNotification(
    title: 'JK-BMS BLE Gateway',
    content: 'Đang kết nối tới mạch BMS và MQTT Broker...',
  );

  // 1. Kết nối MQTT Client
  final client = MqttServerClient(mqttHost, 'jk_bms_gateway_client_${DateTime.now().millisecondsSinceEpoch}');
  client.port = mqttPort;
  client.keepAlivePeriod = 60;
  client.logging(on: false);
  client.onDisconnected = () {
    service.invoke('log', {'msg': 'Mất kết nối với MQTT Broker. Đang thử lại...'});
  };

  final connMessage = MqttConnectMessage()
      .withClientIdentifier(client.clientIdentifier)
      .startClean()
      .withWillQos(MqttQos.atLeastOnce);

  if (mqttUser.isNotEmpty) {
    connMessage.authenticateAs(mqttUser, mqttPass);
  }
  client.connectionMessage = connMessage;

  bool mqttConnected = false;
  try {
    await client.connect();
    mqttConnected = client.connectionStatus!.state == MqttConnectionState.connected;
  } catch (e) {
    service.invoke('log', {'msg': 'Lỗi kết nối MQTT: $e'});
  }

  if (mqttConnected) {
    service.invoke('log', {'msg': 'Đã kết nối MQTT Broker thành công!'});
    
    // Gửi Home Assistant Discovery Config Payload
    final discovery = HaMqttDiscovery(deviceMac: bmsMac, deviceName: "JK-BMS BLE");
    final payloads = discovery.buildDiscoveryPayloads();
    payloads.forEach((topic, configMap) {
      final builder = MqttClientPayloadBuilder();
      builder.addString(jsonEncode(configMap));
      client.publishMessage(topic, MqttQos.atMostOnce, builder.payload!, retain: true);
    });
    service.invoke('log', {'msg': 'Đã gửi HA Discovery Config Payload.'});
  }

  // 2. Kết nối BLE
  BluetoothDevice? targetDevice;
  StreamSubscription<BluetoothConnectionState>? connSub;
  StreamSubscription<List<int>>? notifySub;
  Timer? pollTimer;

  // Lấy đối tượng device từ MAC address
  try {
    targetDevice = BluetoothDevice.fromId(bmsMac);
  } catch (e) {
    service.invoke('log', {'msg': 'Địa chỉ MAC không hợp lệ: $e'});
    return;
  }

  // Khởi tạo bộ ghép gói
  final assembler = JkBmsFrameAssembler(
    onFrameAssembled: (frame) {
      final parsedData = JkBmsParser.decodeJk02CellInfo(frame, is32S: is32S);
      if (parsedData != null) {
        service.invoke('data', parsedData.toJson());
        
        if (mqttConnected && client.connectionStatus!.state == MqttConnectionState.connected) {
          final discovery = HaMqttDiscovery(deviceMac: bmsMac, deviceName: "JK-BMS BLE");
          final builder = MqttClientPayloadBuilder();
          builder.addString(jsonEncode(parsedData.toJson()));
          client.publishMessage(discovery.stateTopic, MqttQos.atMostOnce, builder.payload!);
        }
      }
    },
    onLog: (msg) {
      service.invoke('log', {'msg': 'Assembler: $msg'});
    },
  );

  // Hàm thực hiện kết nối BLE và thiết lập nhận notify
  Future<void> connectBms() async {
    service.invoke('log', {'msg': 'Đang kết nối BLE đến ${targetDevice!.remoteId}...'});
    try {
      await targetDevice!.connect(autoConnect: false, timeout: const Duration(seconds: 15));
      service.invoke('log', {'msg': 'Kết nối BLE thành công!'});

      // Lấy danh sách service
      List<BluetoothService> services = await targetDevice!.discoverServices();
      BluetoothCharacteristic? targetChar;

      for (var s in services) {
        if (s.uuid.toString().toUpperCase().contains('FFE0')) {
          for (var c in s.characteristics) {
            if (c.uuid.toString().toUpperCase().contains('FFE1')) {
              targetChar = c;
              break;
            }
          }
        }
      }

      if (targetChar != null) {
        service.invoke('log', {'msg': 'Đã tìm thấy Characteristic FFE1. Đang subscribe notify...'});
        await targetChar.setNotifyValue(true);
        
        notifySub?.cancel();
        notifySub = targetChar.lastValueStream.listen((value) {
          assembler.addPacket(value);
        });

        // Hẹn giờ định kỳ gửi lệnh 0x96 để yêu cầu dữ liệu
        pollTimer?.cancel();
        pollTimer = Timer.periodic(Duration(seconds: updateInterval), (timer) async {
          if (targetDevice != null) {
            try {
              // Frame command 0x96 (Cell info)
              final cmd = [0xAA, 0x55, 0x90, 0xEB, 0x96, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10];
              await targetChar!.write(cmd, withoutResponse: true);
            } catch (e) {
              service.invoke('log', {'msg': 'Lỗi gửi lệnh đọc dữ liệu: $e'});
            }
          }
        });

      } else {
        service.invoke('log', {'msg': 'Không tìm thấy service FFE0/Characteristic FFE1!'});
      }
    } catch (e) {
      service.invoke('log', {'msg': 'Lỗi kết nối BLE: $e'});
    }
  }

  // Đăng ký lắng nghe trạng thái kết nối để tự động kết nối lại
  connSub = targetDevice.connectionState.listen((state) {
    service.invoke('log', {'msg': 'Trạng thái BLE: ${state.name}'});
    if (state == AndroidServiceInstance) {
      service.playNotification(
        title: 'JK-BMS BLE Gateway',
        content: 'Trạng thái kết nối: ${state.name}',
      );
    }
    if (state == BluetoothConnectionState.disconnected) {
      pollTimer?.cancel();
      // Thử kết nối lại sau 10 giây
      Future.delayed(const Duration(seconds: 10), () {
        connectBms();
      });
    }
  });

  // Gọi kết nối lần đầu
  await connectBms();

  // Giải phóng tài nguyên khi dừng service
  service.on('stopService').listen((event) {
    connSub?.cancel();
    notifySub?.cancel();
    pollTimer?.cancel();
    client.disconnect();
    targetDevice?.disconnect();
  });
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'JK-BMS BLE Gateway',
      theme: ThemeData(
        brightness: Brightness.dark,
        primaryColor: Colors.blueGrey,
        colorScheme: const ColorScheme.dark(primary: Colors.teal),
        useMaterial3: true,
      ),
      home: const HomeScreen(),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final _mqttHostController = TextEditingController();
  final _mqttPortController = TextEditingController(text: '1883');
  final _mqttUserController = TextEditingController();
  final _mqttPassController = TextEditingController();
  final _bmsMacController = TextEditingController();
  final _intervalController = TextEditingController(text: '5');
  bool _is32S = false;

  bool _isServiceRunning = false;
  List<String> _logs = [];
  Map<String, dynamic> _latestData = {};

  @override
  void initState() {
    super.initState();
    _loadSettings();
    _checkServiceStatus();

    // Lắng nghe sự kiện từ background service
    FlutterBackgroundService().on('log').listen((event) {
      if (event != null && event['msg'] != null) {
        setState(() {
          _logs.insert(0, "[${DateTime.now().toString().substring(11, 19)}] ${event['msg']}");
          if (_logs.length > 100) _logs.removeLast();
        });
      }
    });

    FlutterBackgroundService().on('data').listen((event) {
      if (event != null) {
        setState(() {
          _latestData = event;
        });
      }
    });
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _mqttHostController.text = prefs.getString('mqtt_host') ?? '';
      _mqttPortController.text = (prefs.getInt('mqtt_port') ?? 1883).toString();
      _mqttUserController.text = prefs.getString('mqtt_user') ?? '';
      _mqttPassController.text = prefs.getString('mqtt_pass') ?? '';
      _bmsMacController.text = prefs.getString('bms_mac') ?? '';
      _intervalController.text = (prefs.getInt('update_interval') ?? 5).toString();
      _is32S = prefs.getBool('is_32s') ?? false;
    });
  }

  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('mqtt_host', _mqttHostController.text);
    await prefs.setInt('mqtt_port', int.tryParse(_mqttPortController.text) ?? 1883);
    await prefs.setString('mqtt_user', _mqttUserController.text);
    await prefs.setString('mqtt_pass', _mqttPassController.text);
    await prefs.setString('bms_mac', _bmsMacController.text.toUpperCase());
    await prefs.setInt('update_interval', int.tryParse(_intervalController.text) ?? 5);
    await prefs.setBool('is_32s', _is32S);

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Đã lưu cấu hình thành công!')),
    );
  }

  Future<void> _checkServiceStatus() async {
    bool running = await FlutterBackgroundService().isRunning();
    setState(() {
      _isServiceRunning = running;
    });
  }

  void _toggleService() async {
    await _saveSettings(); // Lưu cấu hình trước khi chạy service
    final service = FlutterBackgroundService();
    bool running = await service.isRunning();

    if (running) {
      service.invoke('stopService');
      setState(() {
        _isServiceRunning = false;
        _logs.insert(0, "Đã dừng service chạy ngầm.");
      });
    } else {
      await service.startService();
      setState(() {
        _isServiceRunning = true;
        _logs.insert(0, "Đã khởi chạy service chạy ngầm.");
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('JK-BMS BLE to MQTT Gateway'),
        centerTitle: true,
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _checkServiceStatus,
          )
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Section 1: Cấu hình MQTT
            Card(
              elevation: 4,
              child: Padding(
                padding: const EdgeInsets.all(12.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('1. Cấu hình MQTT Broker', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _mqttHostController,
                      decoration: const InputDecoration(labelText: 'MQTT Host IP', hintText: '192.168.1.100'),
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _mqttPortController,
                            decoration: const InputDecoration(labelText: 'Port'),
                            keyboardType: TextInputType.number,
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: TextField(
                            controller: _intervalController,
                            decoration: const InputDecoration(labelText: 'Interval (giây)'),
                            keyboardType: TextInputType.number,
                          ),
                        ),
                      ],
                    ),
                    TextField(
                      controller: _mqttUserController,
                      decoration: const InputDecoration(labelText: 'Username (nếu có)'),
                    ),
                    TextField(
                      controller: _mqttPassController,
                      decoration: const InputDecoration(labelText: 'Password (nếu có)'),
                      obscureText: true,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            // Section 2: Cấu hình BMS BLE
            Card(
              elevation: 4,
              child: Padding(
                padding: const EdgeInsets.all(12.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('2. Cấu hình JK-BMS BLE', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _bmsMacController,
                      decoration: const InputDecoration(labelText: 'BMS MAC Address', hintText: 'C8:47:8C:12:34:56'),
                    ),
                    SwitchListTile(
                      title: const Text('Sử dụng dòng BMS 32 Cells (JK02_32S)'),
                      subtitle: const Text('Bật nếu dùng mạch BMS s sạc/xả 32 cell'),
                      value: _is32S,
                      onChanged: (val) {
                        setState(() {
                          _is32S = val;
                        });
                      },
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            // Nút lưu & chạy dịch vụ
            ElevatedButton.icon(
              onPressed: _toggleService,
              icon: Icon(_isServiceRunning ? Icons.stop : Icons.play_arrow),
              label: Text(_isServiceRunning ? 'Dừng Gateway Service' : 'Lưu & Khởi chạy Gateway'),
              style: ElevatedButton.styleFrom(
                backgroundColor: _isServiceRunning ? Colors.redAccent : Colors.teal,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 16),
                textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
            ),
            const SizedBox(height: 16),

            // Section 3: Trạng thái & log
            if (_latestData.isNotEmpty) ...[
              Card(
                color: Colors.teal.withOpacity(0.1),
                child: Padding(
                  padding: const EdgeInsets.all(12.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Dữ liệu Pin mới nhất:', style: TextStyle(fontWeight: FontWeight.bold)),
                      const SizedBox(height: 8),
                      Text('Điện áp tổng: ${_latestData['total_voltage']?.toStringAsFixed(2)} V'),
                      Text('Dòng điện: ${_latestData['current']?.toStringAsFixed(2)} A'),
                      Text('Công suất: ${_latestData['power']?.toStringAsFixed(1)} W'),
                      Text('Dung lượng pin (SoC): ${_latestData['state_of_charge']}%'),
                      Text('Nhiệt độ MOS: ${_latestData['temp_mos']?.toStringAsFixed(1)} °C'),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],

            const Text('Nhật ký hoạt động (Logs):', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Container(
              height: 150,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.grey),
                borderRadius: BorderRadius.circular(4),
              ),
              child: ListView.builder(
                padding: const EdgeInsets.all(8),
                itemCount: _logs.length,
                itemBuilder: (context, index) {
                  return Text(_logs[index], style: const TextStyle(fontSize: 12, fontFamily: 'monospace'));
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
