import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_repeater_manager/services/dfu_images.dart';

void main() {
  test('recognises seeded and plain environments', () {
    expect(isSeededEnvironment('rak4631_repeater_ota'), isTrue);
    expect(isSeededEnvironment('rak4631_repeater'), isFalse);
    expect(isSeededEnvironment('xiao_s3_wio'), isFalse);
  });

  test('maps plain and ota names both ways', () {
    expect(otaEnvironmentFor('rak4631_repeater'), 'rak4631_repeater_ota');
    expect(otaEnvironmentFor('rak4631_repeater_ota'), 'rak4631_repeater_ota');
    expect(plainEnvironmentFor('rak4631_repeater_ota'), 'rak4631_repeater');
    expect(plainEnvironmentFor('rak4631_repeater'), 'rak4631_repeater');
  });

  test('seeded nodes take the ota build', () {
    expect(
      dfuEnvironmentFor(
        detectedEnv: 'rak4631_repeater',
        seeded: true,
        availableEnvs: ['rak4631_repeater', 'rak4631_repeater_ota'],
      ),
      'rak4631_repeater_ota',
    );
  });

  test('plain nodes take the plain build', () {
    expect(
      dfuEnvironmentFor(
        detectedEnv: 'rak4631_repeater_ota',
        seeded: false,
        availableEnvs: ['rak4631_repeater', 'rak4631_repeater_ota'],
      ),
      'rak4631_repeater',
    );
  });

  test('falls back to the detected build when the variant is unknown', () {
    expect(
      dfuEnvironmentFor(
        detectedEnv: 'rak4631_repeater_ota',
        seeded: true,
        availableEnvs: ['rak4631_repeater_ota'],
      ),
      'rak4631_repeater_ota',
    );
  });

  test('never silently downgrades a seeded node to the plain build', () {
    expect(
      () => dfuEnvironmentFor(
        detectedEnv: 'rak4631_repeater_ota',
        seeded: true,
        availableEnvs: ['rak4631_repeater'],
      ),
      throwsStateError,
    );
  });
}
