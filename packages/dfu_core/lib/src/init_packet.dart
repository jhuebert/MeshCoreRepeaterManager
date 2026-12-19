import 'dart:typed_data';

import 'crc.dart';

/// Nordic Secure DFU init packet (the `.dat` file) for an application image.
///
/// Layout (little-endian, Adafruit bootloader DFU init packet):
/// `device_type(u16) device_rev(u16) application_version(u32)
///  softdevice_len(u16) softdevice(u16 x n) firmware_crc16(u16)`.
/// The CRC-16 is over the application bytes. The packet is unsigned: no
/// signature is appended, so no new release assets are needed.
const int dfuDeviceType = 0x0052;
const int dfuDeviceRevisionEmpty = 0xFFFF;
const int dfuApplicationVersionUnused = 0xFFFFFFFF;
const int sdReqS140v6 = 0x00B6;
const int sdReqS140v7 = 0x0123;

/// The SoftDevice requirements a MeshCore nRF52 image can boot on. Both
/// S140 generations are listed so one generated packet covers every board;
/// the bootloader accepts any entry matching the running SoftDevice.
const List<int> dfuSoftDeviceRequests = [sdReqS140v6, sdReqS140v7];

/// Unsigned Secure DFU init packet for [appBytes].
class DfuInitPacket {
  const DfuInitPacket({
    required this.deviceType,
    required this.deviceRevision,
    required this.applicationVersion,
    required this.softDeviceRequests,
    required this.firmwareCrc16,
  });

  final int deviceType;
  final int deviceRevision;
  final int applicationVersion;
  final List<int> softDeviceRequests;
  final int firmwareCrc16;

  /// Build the packet for [appBytes], validating every field range.
  /// Throws [ArgumentError] on an empty image or an out-of-range field.
  factory DfuInitPacket.forApplication({
    required List<int> appBytes,
    int deviceType = dfuDeviceType,
    int deviceRevision = dfuDeviceRevisionEmpty,
    int applicationVersion = dfuApplicationVersionUnused,
    List<int> softDeviceRequests = dfuSoftDeviceRequests,
  }) {
    if (appBytes.isEmpty) {
      throw ArgumentError.value(appBytes, 'appBytes', 'image is empty');
    }
    if (deviceType < 0 || deviceType > 0xFFFF) {
      throw ArgumentError.value(deviceType, 'deviceType', 'out of range');
    }
    if (deviceRevision < 0 || deviceRevision > 0xFFFF) {
      throw ArgumentError.value(deviceRevision, 'deviceRevision', 'out');
    }
    if (applicationVersion < 0 || applicationVersion > 0xFFFFFFFF) {
      throw ArgumentError.value(
          applicationVersion, 'applicationVersion', 'out of range');
    }
    if (softDeviceRequests.isEmpty) {
      throw ArgumentError.value(
          softDeviceRequests, 'softDeviceRequests', 'must not be empty');
    }
    for (final sd in softDeviceRequests) {
      if (sd < 0 || sd > 0xFFFF) {
        throw ArgumentError.value(
            softDeviceRequests, 'softDeviceRequests', 'out of range');
      }
    }
    return DfuInitPacket(
      deviceType: deviceType,
      deviceRevision: deviceRevision,
      applicationVersion: applicationVersion,
      softDeviceRequests: List<int>.of(softDeviceRequests),
      firmwareCrc16: crc16CcittFalse(appBytes),
    );
  }

  /// Encoded `.dat` bytes.
  Uint8List encode() {
    final out = BytesBuilder(copy: false)
      ..add(_le16(deviceType))
      ..add(_le16(deviceRevision))
      ..add(_le32(applicationVersion))
      ..add(_le16(softDeviceRequests.length));
    for (final sd in softDeviceRequests) {
      out.add(_le16(sd));
    }
    out.add(_le16(firmwareCrc16));
    return out.toBytes();
  }

  static List<int> _le16(int value) => [value & 0xFF, (value >>> 8) & 0xFF];

  static List<int> _le32(int value) => [
        value & 0xFF,
        (value >>> 8) & 0xFF,
        (value >>> 16) & 0xFF,
        (value >>> 24) & 0xFF,
      ];
}
