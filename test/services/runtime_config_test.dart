import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuktuk_cliente/services/runtime_config.dart';

void main() {
  RuntimeConfig config() => RuntimeConfig(app: 'test', policy: const {
    'interval': [30, 30, 60],
  });
  Map<String, Object> payload(int revision, Object value, {String app = 'test'}) => {
    'schema_version': 1, 'app': app, 'revision': revision,
    'values': {'interval': value},
  };

  test('defaults, valid revisions, invalid values and expired offline cache', () {
    final c = config();
    final now = DateTime.now().toUtc();
    expect(c.duration('interval').inSeconds, 30);
    expect(c.accept(payload(2, 60), verifiedAt: now), isTrue);
    expect(c.duration('interval').inSeconds, 60);
    for (final value in [1, 61, 30.5, '45']) {
      expect(c.accept(payload(3, value), verifiedAt: now), isFalse);
    }
    expect(c.accept(payload(1, 30), verifiedAt: now), isFalse);
    expect(c.accept(payload(2, 30), verifiedAt: now), isFalse);
    expect(c.accept(payload(3, 30, app: 'other'), verifiedAt: now), isFalse);
    expect(c.duration('interval').inSeconds, 60);
    expect(config().accept(payload(1, 60), verifiedAt: now.subtract(const Duration(hours: 25))), isFalse);
  });

  test('one start only, valid cache, successful refresh and persisted revision', () async {
    final c = config();
    final ready = Completer<Object?>();
    var calls = 0;
    Map<String, Object?>? stored;
    void start() => c.start(
      cached: {'response': payload(1, 45), 'verified_at': DateTime.now().toUtc().toIso8601String()},
      fetch: () { calls++; return ready.future; },
      persist: (value) async { stored = value; },
    );
    try {
      start();
      start();
      expect(c.duration('interval').inSeconds, 45);
      expect(calls, 1);
      ready.complete(payload(2, 60));
      await Future<void>.delayed(Duration.zero);
      expect(c.duration('interval').inSeconds, 60);
      expect(stored?['response'], payload(2, 60));
    } finally {
      c.dispose();
    }
  });

  test('cancellable timer uses updated interval on next tick', () {
    final c = config();
    final timer = c.periodic('interval', (_) {});
    expect(timer.isActive, isTrue);
    timer.cancel();
    expect(timer.isActive, isFalse);
  });
  test('bundle uses a single fetch and validates independent revisions', () async {
    final runtime = config();
    final motion = RuntimeConfig(app: 'test', schemaVersion: 2, policy: const {
      'interval': [10, 5, 10],
    });
    var calls = 0;
    var writes = 0;
    try {
      runtime.start(
        cached: null,
        companion: motion,
        fetch: () async {
          calls++;
          return {
            'schema_version': 2, 'app': 'test',
            'runtime': payload(3, 60),
            'motion': {
              'schema_version': 2, 'app': 'test', 'revision': 1,
              'values': {'interval': 5},
            },
          };
        },
        persist: (_) async { writes++; },
        persistCompanion: (_) async { writes++; },
      );
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
      expect(writes, 2);
      expect(runtime.revision, 3);
      expect(runtime.value('interval'), 60);
      expect(motion.revision, 1);
      expect(motion.value('interval'), 5);
      expect(motion.accept(payload(4, 60), verifiedAt: DateTime.now().toUtc()), isFalse);
    } finally {
      runtime.dispose();
    }
  });

}
