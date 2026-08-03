import 'dart:convert';

/// Helper tạo payload cấu hình Home Assistant MQTT Discovery
class HaMqttDiscovery {
  final String deviceMac;
  final String deviceName;

  HaMqttDiscovery({required this.deviceMac, required this.deviceName});

  /// ID duy nhất của thiết bị dựa trên địa chỉ MAC
  String get _deviceId => "jk_bms_${deviceMac.replaceAll(':', '').toLowerCase()}";

  /// MQTT Topic chung để cập nhật trạng thái dữ liệu (dạng JSON)
  String get stateTopic => "homeassistant/sensor/$_deviceId/state";

  /// Lấy thông tin Device chung để gom nhóm các entity trên giao diện HA
  Map<String, dynamic> get _deviceInfo => {
        'identifiers': [_deviceId],
        'name': deviceName,
        'model': 'JK-BMS BLE Gateway',
        'manufacturer': 'Jikong (BMS)',
      };

  /// Tạo danh sách các cấu hình Discovery cho các sensor cơ bản
  Map<String, Map<String, dynamic>> buildDiscoveryPayloads() {
    final Map<String, Map<String, dynamic>> payloads = {};

    // Cấu trúc định nghĩa các Sensor số (Numeric Sensors)
    final sensors = {
      'state_of_charge': {'name': 'State of Charge', 'unit': '%', 'device_class': 'battery', 'icon': 'mdi:battery'},
      'total_voltage': {'name': 'Total Voltage', 'unit': 'V', 'device_class': 'voltage', 'icon': 'mdi:sine-wave'},
      'current': {'name': 'Current', 'unit': 'A', 'device_class': 'current', 'icon': 'mdi:current-ac'},
      'power': {'name': 'Power', 'unit': 'W', 'device_class': 'power', 'icon': 'mdi:flash'},
      'charging_power': {'name': 'Charging Power', 'unit': 'W', 'device_class': 'power', 'icon': 'mdi:battery-charging-100'},
      'discharging_power': {'name': 'Discharging Power', 'unit': 'W', 'device_class': 'power', 'icon': 'mdi:battery-arrow-down'},
      'capacity_remaining': {'name': 'Capacity Remaining', 'unit': 'Ah', 'icon': 'mdi:battery-clock'},
      'nominal_capacity': {'name': 'Nominal Capacity', 'unit': 'Ah', 'icon': 'mdi:battery-text'},
      'temp_mos': {'name': 'MOSFET Temperature', 'unit': '°C', 'device_class': 'temperature', 'icon': 'mdi:thermometer-alert'},
      'temp_sensor_1': {'name': 'Temperature Sensor 1', 'unit': '°C', 'device_class': 'temperature', 'icon': 'mdi:thermometer'},
      'temp_sensor_2': {'name': 'Temperature Sensor 2', 'unit': '°C', 'device_class': 'temperature', 'icon': 'mdi:thermometer'},
      'balancing_current': {'name': 'Balancing Current', 'unit': 'A', 'icon': 'mdi:scale-balance'},
    };

    // Tạo config cho các numeric sensors
    sensors.forEach((key, val) {
      final topic = "homeassistant/sensor/$_deviceId/$key/config";
      final config = {
        'name': "${deviceName} ${val['name']}",
        'unique_id': "${_deviceId}_$key",
        'state_topic': stateTopic,
        'value_template': "{{ value_json.$key }}",
        'device': _deviceInfo,
      };
      if (val['unit'] != null) config['unit_of_measurement'] = val['unit']!;
      if (val['device_class'] != null) config['device_class'] = val['device_class']!;
      if (val['icon'] != null) config['icon'] = val['icon']!;

      payloads[topic] = config;
    });

    // Cấu trúc định nghĩa các Binary Sensors (trạng thái Bật/Tắt)
    final binarySensors = {
      'charging_enabled': {'name': 'Charging Status', 'icon': 'mdi:battery-charging'},
      'discharging_enabled': {'name': 'Discharging Status', 'icon': 'mdi:power-plug'},
      'balancing_enabled': {'name': 'Balancing Status', 'icon': 'mdi:scale-balance'},
    };

    binarySensors.forEach((key, val) {
      final topic = "homeassistant/binary_sensor/$_deviceId/$key/config";
      payloads[topic] = {
        'name': "${deviceName} ${val['name']}",
        'unique_id': "${_deviceId}_$key",
        'state_topic': stateTopic,
        'value_template': "{{ 'ON' if value_json.$key == true else 'OFF' }}",
        'icon': val['icon']!,
        'device': _deviceInfo,
      };
    });

    // Tự động sinh sensor cho Cell Voltages (ví dụ 24 cells)
    for (int i = 1; i <= 24; i++) {
      final cellKey = "cell_voltage_$i";
      final topic = "homeassistant/sensor/$_deviceId/cell_volt_$i/config";
      payloads[topic] = {
        'name': "$deviceName Cell Voltage $i",
        'unique_id': "${_deviceId}_cell_$i",
        'state_topic': stateTopic,
        'value_template': "{{ value_json.cell_voltages[${i - 1}] }}",
        'unit_of_measurement': 'V',
        'device_class': 'voltage',
        'icon': 'mdi:battery-outline',
        'device': _deviceInfo,
      };
    }

    return payloads;
  }
}
