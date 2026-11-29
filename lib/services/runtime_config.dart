import 'dart:async';
import 'dart:math';

/// Public operational configuration. Never authorizes financial or security operations.
/// Keep the contract aligned with get_tuktuk_runtime_config_v1.
class RuntimeConfig {
  RuntimeConfig({required this.app, required this.policy});

  final String app;
  final Map<String, List<int>> policy;
  Map<String, int>? _values;
  int _revision = -1;
  DateTime? _verifiedAt;
  Future<void>? _inFlight;
  Timer? _refreshTimer;
  bool _started = false;
  static const maxAge = Duration(hours: 24);

  int get revision => _revision;

  Duration duration(String key) {
    final limits = policy[key]!;
    final age = _verifiedAt == null ? null : DateTime.now().toUtc().difference(_verifiedAt!);
    final usable = age != null && !age.isNegative && age <= maxAge;
    return Duration(seconds: usable ? (_values?[key] ?? limits[0]) : limits[0]);
  }

  bool accept(Object? raw, {required DateTime verifiedAt}) {
    if (raw is! Map || raw['schema_version'] != 1 || raw['app'] != app) {
      return false;
    }
    final revision = raw['revision'];
    final values = raw['values'];
    if (revision is! int || revision < 0 || revision < _revision || values is! Map ||
        values.length != policy.length) {
      return false;
    }
    final validated = <String, int>{};
    for (final entry in policy.entries) {
      final value = values[entry.key];
      if (value is! int || value < entry.value[1] || value > entry.value[2]) {
        return false;
      }
      validated[entry.key] = value;
    }
    final age = DateTime.now().toUtc().difference(verifiedAt.toUtc());
    if (age.isNegative || age > maxAge) return false;
    if (revision == _revision && _values != null &&
        validated.entries.any((entry) => _values![entry.key] != entry.value)) {
      return false;
    }
    _values = validated;
    _revision = revision;
    _verifiedAt = verifiedAt.toUtc();
    return true;
  }

  void start({
    required Object? cached,
    required Future<Object?> Function() fetch,
    required Future<void> Function(Map<String, Object?> value) persist,
  }) {
    if (_started) return;
    _started = true;
    if (cached is Map) {
      final date = DateTime.tryParse('${cached['verified_at']}');
      if (date != null) accept(cached['response'], verifiedAt: date);
    }
    Future<void> refresh() => _inFlight ??= (() async {
      try {
        final response = await fetch().timeout(const Duration(seconds: 8));
        final now = DateTime.now().toUtc();
        if (accept(response, verifiedAt: now)) {
          await persist({'response': response, 'verified_at': now.toIso8601String()});
        }
      } catch (_) {
        // Offline or unsupported server: keep last valid config until expiry.
      }
    })().whenComplete(() { _inFlight = null; });
    void schedule() {
      _refreshTimer = Timer(Duration(minutes: 30, seconds: Random().nextInt(61)), () {
        unawaited(refresh());
        if (_started) schedule();
      });
    }
    unawaited(refresh());
    schedule();
  }

  void dispose() {
    _started = false;
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  Timer periodic(String key, void Function(Timer) callback, {Duration jitter = Duration.zero}) =>
      _RuntimeTimer(() => duration(key) + jitter, callback);
}

/// Re-evaluate the interval after every tick, with one cancellable timer.
class _RuntimeTimer implements Timer {
  _RuntimeTimer(this._interval, this._callback) { _schedule(); }
  final Duration Function() _interval;
  final void Function(Timer) _callback;
  Timer? _timer;
  bool _active = true;
  int _tick = 0;
  void _schedule() {
    if (!_active) return;
    _timer = Timer(_interval(), () {
      if (!_active) return;
      _tick++;
      try {
        _callback(this);
      } finally {
        _schedule();
      }
    });
  }
  @override
  bool get isActive => _active;
  @override
  int get tick => _tick;
  @override
  void cancel() {
    _active = false;
    _timer?.cancel();
    _timer = null;
  }
}

final runtimeConfig = RuntimeConfig(app: 'cliente', policy: const {
  'fleet_poll_seconds': [30, 30, 60],
  'exchange_poll_seconds': [900, 900, 3600],
  'lite_support_poll_seconds': [900, 300, 900],
});
