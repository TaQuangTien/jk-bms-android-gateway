import 'dart:typed_data';

/// Lớp xử lý ghép các gói BLE Notify phân mảnh từ JK-BMS
class JkBmsFrameAssembler {
  final List<int> _buffer = [];
  final Function(Uint8List) onFrameAssembled;
  final Function(String) onLog;

  static const int minResponseSize = 300;

  JkBmsFrameAssembler({required this.onFrameAssembled, required this.onLog});

  /// Nhận dữ liệu phân mảnh từ BLE characteristic notification
  void addPacket(List<int> data) {
    if (data.isEmpty) return;

    // Nếu phát hiện Header bắt đầu gói mới (0x55 0xAA 0xEB 0x90)
    if (data.length >= 4 &&
        data[0] == 0x55 &&
        data[1] == 0xAA &&
        data[2] == 0xEB &&
        data[3] == 0x90) {
      _buffer.clear();
    }

    _buffer.addAll(data);

    // Kiểm tra xem đã nhận đủ frame (đối với JK02 BLE frame là 300 bytes)
    if (_buffer.length >= minResponseSize) {
      final frame = Uint8List.fromList(_buffer.sublist(0, minResponseSize));
      _buffer.removeRange(0, minResponseSize); // Dọn dẹp buffer phần đã xử lý

      // Kiểm tra CRC của khung dữ liệu
      if (_checkCrc(frame)) {
        onFrameAssembled(frame);
      } else {
        onLog("CRC check failed!");
      }
    }
  }

  /// Tính checksum CRC (tổng các byte từ 0 đến len-1)
  bool _checkCrc(Uint8List frame) {
    int computedCrc = 0;
    for (int i = 0; i < frame.length - 1; i++) {
      computedCrc = (computedCrc + frame[i]) & 0xFF;
    }
    int remoteCrc = frame[frame.length - 1];
    return computedCrc == remoteCrc;
  }

  void clear() {
    _buffer.clear();
  }
}
