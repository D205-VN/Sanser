/// What this phone measured during one session, sent once when it ends so the
/// stream advisor can learn from phone sessions too.
class SessionQualityTracker {
  /// Shorter sessions say little about the route.
  static const minimumSeconds = 20;

  final List<double> _rtt = [];
  final List<double> _fps = [];
  int? _firstAtMs, _lastAtMs;

  void reset() {
    _rtt.clear();
    _fps.clear();
    _firstAtMs = null;
    _lastAtMs = null;
  }

  /// One telemetry sample; [atMs] is a monotonic clock.
  void add({required int atMs, num? rttMs, num? fps}) {
    if (rttMs != null && rttMs.isFinite && rttMs >= 0 && rttMs < 5000) {
      _rtt.add(rttMs.toDouble());
    }
    if (fps != null && fps.isFinite && fps > 0 && fps <= 240) {
      _fps.add(fps.toDouble());
    }
    _firstAtMs ??= atMs;
    _lastAtMs = atMs;
  }

  /// The report body without the device, or null when there is nothing worth
  /// sending. Clears the tracker so a session is reported once.
  Map<String, Object>? take() {
    final first = _firstAtMs, last = _lastAtMs;
    final seconds = first == null || last == null ? 0 : (last - first) ~/ 1000;
    final rtt = _median(_rtt), fps = _median(_fps);
    reset();
    if (seconds < minimumSeconds || (rtt == null && fps == null)) return null;
    return {
      'seconds': seconds,
      if (rtt != null) 'rttMs': _round(rtt),
      if (fps != null) 'fps': _round(fps),
    };
  }

  static double _round(double value) => (value * 10).roundToDouble() / 10;

  // The median ignores a single stall or a burst after one.
  static double? _median(List<double> values) {
    if (values.isEmpty) return null;
    final sorted = [...values]..sort();
    final middle = sorted.length ~/ 2;
    return sorted.length.isOdd
        ? sorted[middle]
        : (sorted[middle - 1] + sorted[middle]) / 2;
  }
}
