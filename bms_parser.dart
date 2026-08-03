import 'dart:typed_data';
import 'dart:math';

/// Trạng thái dữ liệu parse được từ JK-BMS
class JkBmsData {
  final List<double> cellVoltages;
  final List<double> cellResistances;
  final double totalVoltage;
  final double current;
  final double power;
  final double chargingPower;
  final double dischargingPower;
  final double tempSensor1;
  final double tempSensor2;
  final double tempMos;
  final double balancingCurrent;
  final int balancerStatus; // 0: Idle, 1: Balancing
  final double stateOfCharge; // %
  final double capacityRemaining; // Ah
  final double nominalCapacity; // Ah
  final double chargingCycles;
  final double stateOfHealth; // %
  final double totalRuntimeSeconds;
  final bool isChargingEnabled;
  final bool isDischargingEnabled;
  final bool isBalancingEnabled;

  JkBmsData({
    required this.cellVoltages,
    required this.cellResistances,
    required this.totalVoltage,
    required this.current,
    required this.power,
    required this.chargingPower,
    required this.dischargingPower,
    required this.tempSensor1,
    required this.tempSensor2,
    required this.tempMos,
    required this.balancingCurrent,
    required this.balancerStatus,
    required this.stateOfCharge,
    required this.capacityRemaining,
    required this.nominalCapacity,
    required this.chargingCycles,
    required this.stateOfHealth,
    required this.totalRuntimeSeconds,
    required this.isChargingEnabled,
    required this.isDischargingEnabled,
    required this.isBalancingEnabled,
  });

  Map<String, dynamic> toJson() {
    return {
      'cell_voltages': cellVoltages,
      'cell_resistances': cellResistances,
      'total_voltage': totalVoltage,
      'current': current,
      'power': power,
      'charging_power': chargingPower,
      'discharging_power': dischargingPower,
      'temp_sensor_1': tempSensor1,
      'temp_sensor_2': tempSensor2,
      'temp_mos': tempMos,
      'balancing_current': balancingCurrent,
      'balancer_status': balancerStatus == 1 ? "Balancing" : "Idle",
      'state_of_charge': stateOfCharge,
      'capacity_remaining': capacityRemaining,
      'nominal_capacity': nominalCapacity,
      'charging_cycles': chargingCycles,
      'state_of_health': stateOfHealth,
      'total_runtime_seconds': totalRuntimeSeconds,
      'charging_enabled': isChargingEnabled,
      'discharging_enabled': isDischargingEnabled,
      'balancing_enabled': isBalancingEnabled,
    };
  }
}

/// Bộ giải mã dữ liệu JK02 BLE frame
class JkBmsParser {
  /// Giải mã mảng 300 bytes nhận được từ BLE
  /// [is32S] = true nếu mạch dùng JK02_32S (BMS 32 cells), ngược lại dùng JK02_24S
  static JkBmsData? decodeJk02CellInfo(Uint8List data, {bool is32S = false}) {
    if (data.length < 300) return null;

    // Helper functions để lấy 16-bit và 32-bit little-endian
    int get16Bit(int index) {
      return (data[index + 1] << 8) | data[index];
    }

    int get32Bit(int index) {
      return (get16Bit(index + 2) << 16) | get16Bit(index);
    }

    // Helper function lấy số thực có dấu 16-bit
    double get16BitSignedTemp(int index) {
      int val = get16Bit(index);
      // Chuyển đổi sang signed 16-bit
      if (val & 0x8000 != 0) {
        val = val - 0x10000;
      }
      return val * 0.1;
    }

    int offset = is32S ? 16 : 0;
    int cellsCount = 24 + (is32S ? 8 : 0); // 24 hoặc 32 cells

    // 1. Parse Cell Voltages & Resistances
    List<double> cellVoltages = [];
    List<double> cellResistances = [];
    for (int i = 0; i < cellsCount; i++) {
      double voltage = get16Bit(i * 2 + 6) * 0.001;
      double resistance = get16Bit(i * 2 + 64 + (is32S ? 16 : 0)) * 0.001;
      cellVoltages.add(voltage);
      cellResistances.add(resistance);
    }

    // 2. Parse Total Battery Voltage & Current
    int doubleOffset = offset * 2;
    double totalVoltage = get32Bit(118 + doubleOffset) * 0.001;
    
    // Dòng điện (signed 32-bit, coeff 0.001)
    int rawCurrent = get32Bit(126 + doubleOffset);
    if (rawCurrent & 0x80000000 != 0) {
      rawCurrent = rawCurrent - 0x100000000;
    }
    double current = rawCurrent * 0.001;

    double power = totalVoltage * current;
    double chargingPower = max(0.0, power);
    double dischargingPower = power < 0 ? power.abs() : 0.0;

    // 3. Parse Temperatures (nhiệt độ)
    double tempSensor1 = get16BitSignedTemp(130 + doubleOffset);
    double tempSensor2 = get16BitSignedTemp(132 + doubleOffset);
    double tempMos = 0.0;
    if (is32S) {
      // 32S dùng byte 112+doubleOffset cho mosfet temp
      int val = get16Bit(112 + doubleOffset);
      if (val & 0x8000 != 0) val = val - 0x10000;
      tempMos = val * 0.1;
    } else {
      int val = get16Bit(134 + doubleOffset);
      if (val & 0x8000 != 0) val = val - 0x10000;
      tempMos = val * 0.1;
    }

    // 4. Balancing Current & Status
    double balancingCurrent = get16Bit(138 + doubleOffset) * 0.001;
    int balancerStatus = data[140 + doubleOffset]; // 0: Idle, 1+: Balancing

    // 5. SoC, Capacity
    double stateOfCharge = data[141 + doubleOffset].toDouble();
    double capacityRemaining = get32Bit(142 + doubleOffset) * 0.001;
    double nominalCapacity = get32Bit(146 + doubleOffset) * 0.001;
    double chargingCycles = get32Bit(150 + doubleOffset).toDouble();
    double stateOfHealth = data[158 + doubleOffset].toDouble();
    double totalRuntimeSeconds = get32Bit(162 + doubleOffset).toDouble();

    // 6. MOSFET states
    bool isChargingEnabled = data[166 + doubleOffset] == 0x01;
    bool isDischargingEnabled = data[167 + doubleOffset] == 0x01;
    bool isPrecharging = data[168 + doubleOffset] == 0x01;
    bool isBalancingEnabled = data[169 + doubleOffset] == 0x01;

    return JkBmsData(
      cellVoltages: cellVoltages,
      cellResistances: cellResistances,
      totalVoltage: totalVoltage,
      current: current,
      power: power,
      chargingPower: chargingPower,
      dischargingPower: dischargingPower,
      tempSensor1: tempSensor1,
      tempSensor2: tempSensor2,
      tempMos: tempMos,
      balancingCurrent: balancingCurrent,
      balancerStatus: balancerStatus,
      stateOfCharge: stateOfCharge,
      capacityRemaining: capacityRemaining,
      nominalCapacity: nominalCapacity,
      chargingCycles: chargingCycles,
      stateOfHealth: stateOfHealth,
      totalRuntimeSeconds: totalRuntimeSeconds,
      isChargingEnabled: isChargingEnabled,
      isDischargingEnabled: isDischargingEnabled,
      isBalancingEnabled: isBalancingEnabled,
    );
  }
}
