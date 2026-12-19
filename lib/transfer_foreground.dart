import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// What the Android transfer notification should say for one session.
///
/// [id] is a stable session key chosen by the caller (`outgoing`,
/// `incoming`), never a file path. [title] and [text] are already localized
/// by the caller and must not contain absolute paths: a file's display name
/// is enough for the person watching the transfer. [total] of zero means the
/// size is genuinely unknown and the notification shows indeterminate
/// progress instead of an invented percentage.
class TransferNotice {
  const TransferNotice({
    required this.id,
    required this.title,
    required this.text,
    this.done = 0,
    this.total = 0,
    this.actionLabel,
    this.channelName,
  });

  final String id, title, text;
  final int done, total;

  /// Label of the single notification button, or null for no button.
  final String? actionLabel;

  /// Localized notification-channel name, applied when the service starts.
  final String? channelName;

  bool get known => total > 0;
  bool get complete => known && done >= total;

  Map<String, Object?> toChannel() => {
    'id': id,
    'title': title,
    'text': text,
    'done': total <= 0 ? 0 : done.clamp(0, total),
    'total': total < 0 ? 0 : total,
    'actionLabel': actionLabel,
    'channelName': channelName,
  };
}

/// Sends one platform-channel call. Injectable so tests need no Android.
typedef TransferChannelCall =
    Future<Object?> Function(String method, Map<String, Object?>? arguments);

class _Session {
  _Session(this.notice, this.onAction);
  TransferNotice notice;
  void Function()? onAction;
}

/// Keeps the Android process alive, with a progress notification, while a
/// transfer that the Flutter engine owns is running.
///
/// The native `TransferForegroundService` is deliberately dumb: it holds a
/// foreground-service notification and a partial wake lock, renders the
/// state sent from here, and forwards the notification button back. It does
/// not open sockets or files, so the transfer engine, resume rules, and
/// verification stay in Dart exactly as on other platforms. The price of
/// that split is honest: if the Flutter engine dies (the user swipes the app
/// away, force-stops it, or the OS kills the process anyway) the transfer
/// stops and the service stops with it rather than showing a zombie
/// notification. Saved chunks still resume on the next attempt.
///
/// Sessions are reference counted by [TransferNotice.id]: an outgoing and
/// an incoming transfer can overlap, the service runs until the last one
/// ends, and the notification shows the earliest active session, switching
/// to the next when that one ends. Nothing here ever throws into a transfer:
/// a refused foreground-service start (app in the background on Android 12+,
/// the Android 15 `dataSync` time limit, a missing channel) simply means
/// the transfer continues without keep-alive.
///
/// On every platform other than Android all methods are no-ops.
class TransferForeground {
  TransferForeground({
    bool? supported,
    TransferChannelCall? call,
    DateTime Function()? now,
    this.minUpdateInterval = const Duration(milliseconds: 800),
  }) : supported = supported ?? Platform.isAndroid,
       _call = call,
       _now = now ?? DateTime.now {
    if (this.supported && call == null) {
      channel.setMethodCallHandler(_onNativeCall);
    }
  }

  static const channel = MethodChannel('app.airlink.airlink/transfer');

  final bool supported;

  /// Progress events arrive several times a second; notifications do not
  /// need to. Terminal and title/button changes are always sent at once.
  final Duration minUpdateInterval;

  final TransferChannelCall? _call;
  final DateTime Function() _now;
  final _sessions = <String, _Session>{};
  Future<void> _tail = Future<void>.value();
  bool _running = false;
  bool _permissionAsked = false;
  TransferNotice? _sent;
  DateTime? _sentAt;

  bool has(String id) => _sessions.containsKey(id);
  bool get active => _sessions.isNotEmpty;

  /// Whether the native service confirmed it is running. Diagnostics only;
  /// a transfer must behave the same either way.
  bool get serviceRunning => _running;

  Future<Object?> _invoke(String method, [Map<String, Object?>? arguments]) {
    final call = _call;
    if (call != null) return call(method, arguments);
    return channel.invokeMethod<Object?>(method, arguments);
  }

  /// Serializes channel work so a fast transfer cannot stop the service
  /// before its start has been delivered, or update it after its stop.
  Future<T> _serial<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Begins a session, or updates it when [TransferNotice.id] already
  /// exists. Safe to call on every progress event.
  ///
  /// [onAction] runs when the person taps the notification button while
  /// this session is the one displayed; pass the same pause/cancel the UI
  /// button calls. [requestNotificationPermission] should be true only for
  /// a transfer the person just started on screen: Android 13+ is then
  /// asked once per process, and a refusal never blocks the transfer or the
  /// service (the system still lists it in the task manager, it just hides
  /// the notification). A new session is also the only moment a failed
  /// service start is retried, so progress events cannot spam the system
  /// with background-start attempts.
  ///
  /// Returns whether the native service is running afterwards.
  Future<bool> show(
    TransferNotice notice, {
    void Function()? onAction,
    bool requestNotificationPermission = false,
  }) {
    if (!supported) return Future<bool>.value(false);
    return _serial(() async {
      final existing = _sessions[notice.id];
      if (existing == null) {
        _sessions[notice.id] = _Session(notice, onAction);
        if (requestNotificationPermission && !_permissionAsked) {
          _permissionAsked = true;
          await _guarded(() => _invoke('requestNotificationPermission'));
        }
        if (!_running) {
          _running =
              await _guarded(
                () => _invoke('start', _displayed().toChannel()),
              ) ==
              true;
          if (_running) _remember(_displayed());
          return _running;
        }
        if (_displayed().id == notice.id) {
          await _guarded(() => _invoke('update', notice.toChannel()));
          _remember(notice);
        }
        // Otherwise another session owns the notification; this one only
        // keeps the process alive until it is displayed.
        return true;
      }
      existing.notice = notice;
      if (onAction != null) existing.onAction = onAction;
      if (_running && _displayed().id == notice.id && _worthSending(notice)) {
        await _guarded(() => _invoke('update', notice.toChannel()));
        _remember(notice);
      }
      return _running;
    });
  }

  /// Ends one session. The service stops only when no session remains;
  /// otherwise the notification switches to the next session at once.
  Future<void> end(String id) {
    if (!supported) return Future<void>.value();
    return _serial(() async {
      if (_sessions.remove(id) == null) return;
      if (!_running) return;
      if (_sessions.isEmpty) {
        _running = false;
        _sent = null;
        _sentAt = null;
        await _guarded(() => _invoke('stop'));
      } else {
        final next = _displayed();
        await _guarded(() => _invoke('update', next.toChannel()));
        _remember(next);
      }
    });
  }

  /// Ends every session and stops the service, for disconnect/dispose.
  Future<void> endAll() {
    if (!supported) return Future<void>.value();
    return _serial(() async {
      _sessions.clear();
      if (!_running) return;
      _running = false;
      _sent = null;
      _sentAt = null;
      await _guarded(() => _invoke('stop'));
    });
  }

  TransferNotice _displayed() => _sessions.values.first.notice;

  void _remember(TransferNotice notice) {
    _sent = notice;
    _sentAt = _now();
  }

  bool _worthSending(TransferNotice notice) {
    final sent = _sent;
    final sentAt = _sentAt;
    if (sent == null || sentAt == null || sent.id != notice.id) return true;
    if (notice.title != sent.title ||
        notice.actionLabel != sent.actionLabel ||
        notice.complete != sent.complete ||
        notice.known != sent.known) {
      return true;
    }
    return _now().difference(sentAt) >= minUpdateInterval;
  }

  Future<Object?> _guarded(Future<Object?> Function() operation) async {
    try {
      return await operation();
    } on PlatformException catch (error) {
      debugPrint('AirLink transfer service: ${error.code}');
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<Object?> _onNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'action':
        final arguments = call.arguments;
        onNativeAction(arguments is Map ? arguments['id'] as String? : null);
      case 'stopped':
        onNativeStopped();
    }
    return null;
  }

  /// The notification button was tapped. Only the displayed session has a
  /// button, and a stale tap for an ended session does nothing.
  @visibleForTesting
  void onNativeAction(String? id) {
    if (id == null || _sessions.isEmpty || _displayed().id != id) return;
    _sessions[id]?.onAction?.call();
  }

  /// The system stopped the service (time limit, task removed, a start the
  /// OS refused after accepting the intent). Sessions stay recorded so
  /// their end still balances, but no progress event tries to restart it;
  /// the next new session may.
  @visibleForTesting
  void onNativeStopped() {
    unawaited(
      _serial(() async {
        _running = false;
        _sent = null;
        _sentAt = null;
      }),
    );
  }
}
