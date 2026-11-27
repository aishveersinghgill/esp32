class SensorReading {
  const SensorReading({
    required this.leftCm,
    required this.rightCm,
    required this.downCm,
    required this.state,
  });

  final double? leftCm;
  final double? rightCm;
  final double? downCm;
  final String state;

  factory SensorReading.fromJson(Map<String, dynamic> json) {
    double? distance(String key) {
      final value = json[key];
      if (value is num && value >= 0) {
        return value.toDouble();
      }
      return null;
    }

    final state = json['state'];
    if (state is! String || !{'clear', 'warning', 'danger'}.contains(state)) {
      throw const FormatException('Unknown sensor state');
    }

    return SensorReading(
      leftCm: distance('left'),
      rightCm: distance('right'),
      downCm: distance('down'),
      state: state,
    );
  }
}
