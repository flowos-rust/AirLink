import 'package:airlink/transfer_foreground.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records channel calls and answers like TransferServiceBridge.
class FakeNative {
  final calls = <(String, Map<String, Object?>?)>[];
  bool startResult = true;
  Object? failure;

  Future<Object?> call(String method, Map<String, Object?>? arguments) async {
    calls.add((method, arguments));
    final error = failure;
    if (error != null) throw error;
    return method == 'start' ? startResult : true;
  }

  List<String> get methods => [for (final (method, _) in calls) method];
  int count(String method) => methods.where((m) => m == method).length;
  Map<String, Object?>? lastArguments(String method) =>
      calls.lastWhere((call) => call.$1 == method).$2;
}

TransferNotice notice(
  String id, {
  String title = 'Sending files',
  int done = 0,
  int total = 1000,
}) => TransferNotice(
  id: id,
  title: title,
  text: 'photo.jpg',
  done: done,
  total: total,
  actionLabel: 'Pause',
);

void main() {
  late FakeNative native;
  late DateTime now;
  late TransferForeground foreground;

  setUp(() {
    native = FakeNative();
    now = DateTime(2026, 12, 12);
    foreground = TransferForeground(
      supported: true,
      call: native.call,
      now: () => now,
    );
  });

  test('unsupported platforms never touch a channel', () async {
    final other = TransferForeground(supported: false, call: native.call);
    expect(await other.show(notice('outgoing')), isFalse);
    await other.endAll();
    expect(native.calls, isEmpty);
  });

  test('permission is asked once per process, only when requested', () async {
    await foreground.show(notice('incoming'));
    expect(native.count('requestNotificationPermission'), 0);
    await foreground.end('incoming');

    await foreground.show(
      notice('outgoing'),
      requestNotificationPermission: true,
    );
    await foreground.end('outgoing');
    await foreground.show(
      notice('outgoing'),
      requestNotificationPermission: true,
    );
    expect(native.count('requestNotificationPermission'), 1);
    expect(native.count('start'), 3);
    expect(foreground.serviceRunning, isTrue);
  });

  test('progress is throttled, terminal and title changes are not', () async {
    await foreground.show(notice('outgoing'));
    await foreground.show(notice('outgoing', done: 100));
    now = now.add(const Duration(milliseconds: 400));
    await foreground.show(notice('outgoing', done: 200));
    expect(native.count('update'), 0);

    now = now.add(const Duration(milliseconds: 400));
    await foreground.show(notice('outgoing', done: 300));
    expect(native.count('update'), 1);
    expect(native.lastArguments('update')?['done'], 300);

    // Paused must be visible at once, not up to an interval later.
    await foreground.show(
      notice('outgoing', title: 'Receiving paused', done: 300),
    );
    expect(native.count('update'), 2);
    await foreground.show(
      notice('outgoing', title: 'Receiving paused', done: 1000),
    );
    expect(native.count('update'), 3);
  });

  test('overlapping sessions keep the service until the last ends', () async {
    await foreground.show(notice('incoming', title: 'Receiving files'));
    await foreground.show(notice('outgoing', done: 10));
    now = now.add(const Duration(seconds: 5));
    // The hidden session is recorded, not rendered over the displayed one.
    await foreground.show(notice('outgoing', done: 500));
    expect(native.methods, ['start']);
    expect(native.lastArguments('start')?['id'], 'incoming');

    await foreground.end('incoming');
    expect(native.methods, ['start', 'update']);
    expect(native.lastArguments('update')?['id'], 'outgoing');
    expect(native.lastArguments('update')?['done'], 500);

    await foreground.end('outgoing');
    expect(native.methods, ['start', 'update', 'stop']);
    await foreground.end('outgoing');
    expect(native.count('stop'), 1);
  });

  test('a refused start is retried for a new session, not per event', () async {
    native.startResult = false;
    expect(await foreground.show(notice('incoming')), isFalse);
    now = now.add(const Duration(seconds: 30));
    await foreground.show(notice('incoming', done: 500));
    expect(native.methods, ['start']);

    native.startResult = true;
    expect(await foreground.show(notice('outgoing')), isTrue);
    expect(native.count('start'), 2);
    // The earliest session is still the one displayed.
    expect(native.lastArguments('start')?['id'], 'incoming');
  });

  test('channel failures never reach the transfer', () async {
    native.failure = PlatformException(code: 'FGS');
    expect(await foreground.show(notice('outgoing')), isFalse);
    await foreground.endAll();

    native.failure = MissingPluginException();
    expect(await foreground.show(notice('outgoing')), isFalse);
    expect(foreground.active, isTrue);
  });

  test('the notification button only acts on the displayed session', () async {
    var incoming = 0, outgoing = 0;
    await foreground.show(notice('incoming'), onAction: () => incoming++);
    await foreground.show(notice('outgoing'), onAction: () => outgoing++);

    foreground.onNativeAction('outgoing');
    foreground.onNativeAction(null);
    expect((incoming, outgoing), (0, 0));

    foreground.onNativeAction('incoming');
    expect((incoming, outgoing), (1, 0));

    await foreground.end('incoming');
    foreground.onNativeAction('incoming');
    foreground.onNativeAction('outgoing');
    expect((incoming, outgoing), (1, 1));
  });

  test('a system stop is not fought by progress events', () async {
    await foreground.show(notice('incoming'));
    foreground.onNativeStopped();
    now = now.add(const Duration(seconds: 30));
    await foreground.show(notice('incoming', done: 500));
    expect(native.methods, ['start']);
    expect(foreground.serviceRunning, isFalse);

    await foreground.end('incoming');
    expect(native.count('stop'), 0);
    await foreground.show(notice('outgoing'));
    expect(native.count('start'), 2);
  });

  test('notices clamp bytes and keep unknown totals unknown', () {
    expect(notice('x', done: 2000).toChannel()['done'], 1000);
    expect(notice('x', done: -5).toChannel()['done'], 0);
    final unknown = notice('x', done: 500, total: 0).toChannel();
    expect(unknown['done'], 0);
    expect(unknown['total'], 0);
    expect(notice('x', total: 0).complete, isFalse);
  });
}
