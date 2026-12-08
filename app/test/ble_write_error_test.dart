import 'package:device_link/device_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_repeater_manager/app_state.dart';
import 'package:meshcore_repeater_manager/services/ble_device_link.dart';

void main() {
  test('a failed BLE write is typed as lost contact, not a raw error',
      () async {
    // flutter_blue_plus surfaces GATT failures as its own exception types;
    // whatever the write throws, the link must hand callers the typed
    // disconnected error so a transfer pauses on it instead of failing.
    final error = bleWriteDisconnected(StateError('device gone'));

    expect(error.kind, DeviceCommandErrorKind.disconnected);
    expect(error.message, contains('BLE write failed'));
    expect(isContactLostError(error), isTrue);
  });
}
