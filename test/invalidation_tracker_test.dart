import 'package:mediastash/src/internal/invalidation_tracker.dart';
import 'package:test/test.dart';

void main() {
  late InvalidationTracker tracker;
  setUp(() => tracker = InvalidationTracker());

  test('a new ticket is valid', () {
    expect(tracker.begin('a').isValid, isTrue);
  });

  test('invalidating a key voids its older tickets only', () {
    final older = tracker.begin('a');
    final other = tracker.begin('b');
    tracker.invalidate('a');
    final newer = tracker.begin('a');

    expect(older.isValid, isFalse);
    expect(other.isValid, isTrue);
    expect(newer.isValid, isTrue);
  });

  test('invalidateAll voids every open ticket', () {
    final tickets = [tracker.begin('a'), tracker.begin('b')];
    tracker.invalidateAll();
    expect(tickets.map((t) => t.isValid), everyElement(isFalse));
    expect(tracker.openCount, 0);
  });

  test('releasing an old ticket does not drop a newer one', () {
    final older = tracker.begin('a');
    tracker.invalidate('a');
    final newer = tracker.begin('a');
    tracker.release(older);
    tracker.release(older);
    expect(tracker.openCount, 1);

    tracker.invalidate('a');
    expect(newer.isValid, isFalse);
  });

  test('holds nothing once tickets are released', () {
    final first = tracker.begin('a');
    final second = tracker.begin('a');
    tracker
      ..release(first)
      ..release(second);
    expect(tracker.openCount, 0);
  });
}
