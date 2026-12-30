import 'dart:async';

import 'package:mediastash/src/internal/key_lock.dart';
import 'package:test/test.dart';

void main() {
  late KeyLock lock;
  late List<String> log;
  setUp(() {
    lock = KeyLock();
    log = [];
  });

  Future<void> Function() step(String name, [Future<void>? until]) => () async {
        log.add('start $name');
        if (until != null) await until;
        log.add('end $name');
      };

  test('runs work on one key in order, and other keys alongside', () async {
    final gate = Completer<void>();
    final work = [
      lock.withKey('a', step('1', gate.future)),
      lock.withKey('a', step('2')),
      lock.withKey('b', step('3')),
    ];
    await pumpEventQueue();
    expect(log, ['start 1', 'start 3', 'end 3']);
    gate.complete();
    await Future.wait(work);
    expect(log.skip(3), ['end 1', 'start 2', 'end 2']);
    expect(lock.busyKeys, 0);
  });

  test('exclusive work waits for earlier keys and holds back later ones',
      () async {
    final first = Completer<void>();
    final alone = Completer<void>();
    final work = [
      lock.withKey('a', step('1', first.future)),
      lock.exclusive(step('x', alone.future)),
      lock.withKey('b', step('2')),
    ];
    await pumpEventQueue();
    expect(log, ['start 1']);
    first.complete();
    await pumpEventQueue();
    expect(log, ['start 1', 'end 1', 'start x']);
    alone.complete();
    await Future.wait(work);
    expect(log.skip(3), ['end x', 'start 2', 'end 2']);
  });

  test('reports a key as busy while work is queued or exclusive work runs',
      () async {
    final gate = Completer<void>();
    expect(lock.isBusy('a'), isFalse);
    final keyed = lock.withKey('a', step('1', gate.future));
    expect(lock.isBusy('a'), isTrue);
    expect(lock.isBusy('b'), isFalse);
    final alone = lock.exclusive(step('x'));
    expect(lock.isBusy('b'), isTrue);
    gate.complete();
    await Future.wait([keyed, alone]);
    expect(lock.isBusy('a'), isFalse);
    expect(lock.isBusy('b'), isFalse);
  });

  test('a failure does not block the queue', () async {
    final failed = lock.withKey<void>('a', () async => throw StateError('no'));
    final next = lock.withKey('a', step('1'));
    await expectLater(failed, throwsStateError);
    await next;
    await expectLater(lock.exclusive<void>(() async => throw StateError('no')),
        throwsStateError);
    await lock.withKey('a', step('2'));
    expect(log, ['start 1', 'end 1', 'start 2', 'end 2']);
  });
}
