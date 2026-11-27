import 'package:flutter_test/flutter_test.dart';
import 'package:walkaid_companion/models/sensor_reading.dart';

void main() {
  test('parses the sensor notification and maps no-echo readings to null', () {
    final reading = SensorReading.fromJson({
      'left': 42.5,
      'right': -1,
      'down': 150,
      'state': 'warning',
    });

    expect(reading.leftCm, 42.5);
    expect(reading.rightCm, isNull);
    expect(reading.downCm, 150);
    expect(reading.state, 'warning');
  });

  test('rejects unknown sensor states', () {
    expect(
      () => SensorReading.fromJson({
        'left': 30,
        'right': 40,
        'down': 50,
        'state': 'unknown',
      }),
      throwsFormatException,
    );
  });
}
