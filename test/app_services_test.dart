import 'package:airlink/app_services.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  bool diagnostics = false;
  bool updates = false;
  setUp(() {
    calls.clear();
    diagnostics = false;
    updates = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AppServices.channel, (call) async {
          calls.add(call);
          if (call.method == 'setDiagnostics') {
            diagnostics = (call.arguments as Map)['enabled'] == true;
          }
          if (call.method == 'setUpdates') {
            updates = (call.arguments as Map)['enabled'] == true;
          }
          if (call.method == 'getState' ||
              call.method == 'setDiagnostics' ||
              call.method == 'setUpdates') {
            return {
              'ready': true,
              'diagnostics': diagnostics,
              'updates': updates,
              'notificationsAllowed': false,
              'project': 'test-project',
            };
          }
          return null;
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AppServices.channel, null),
  );
  test(
    'diagnostics require opt-in and allowlisted fields never include file data',
    () async {
      final service = AppServices(android: true);
      await service.initialize();
      await service.event('transfer_started', {'file_count': 1});
      expect(calls.where((c) => c.method == 'logEvent'), isEmpty);
      await service.setDiagnostics(true);
      await service.event('transfer_started', {
        'file_count': 2,
        'direction': 'upload',
        'filename': 'private.jpg',
        'screen_name': '/private/path',
        'secret': 'pairing-secret',
      });
      final args = calls.last.arguments as Map;
      expect(args['parameters'], {'file_count': 2, 'direction': 'upload'});
      final before = calls.length;
      await service.event('arbitrary_name', {'file_count': 2});
      expect(calls.length, before);
      await service.recordError(
        FileSystemExceptionForTest(),
        StackTrace.fromString(
          '#0 App.transfer (package:airlink/controller.dart:5:1)',
        ),
      );
      expect(
        (calls.last.arguments as Map)['kind'],
        'FileSystemExceptionForTest',
      );
      expect(calls.last.arguments.toString(), isNot(contains('private-photo')));
      service.dispose();
    },
  );
  test(
    'unsupported platforms make no calls; optional initialization failure is contained',
    () async {
      final desktop = AppServices(android: false);
      await desktop.initialize();
      expect(calls, isEmpty);
      desktop.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            AppServices.channel,
            (_) async => throw PlatformException(code: 'UNAVAILABLE'),
          );
      final android = AppServices(android: true);
      await android.initialize();
      expect(android.ready, isFalse);
      android.dispose();
    },
  );
  test(
    'values are allowlisted per key and file_count is the only bounded number',
    () async {
      final service = AppServices(android: true);
      await service.initialize();
      await service.setDiagnostics(true);
      await service.event('transfer_started', {
        // Valid values, but for other fields.
        'screen_name': 'upload',
        'direction': 'home',
        'language': 'large',
        'byte_bucket': 'ar',
        'source': 'download',
        // An address encoded as one large integer, and a string count.
        'file_count': 3232235521,
      });
      expect((calls.last.arguments as Map)['parameters'], isEmpty);
      await service.event('screen_view', {
        'screen_name': 7,
        'direction': 192168001,
        'file_count': -1,
      });
      expect((calls.last.arguments as Map)['parameters'], isEmpty);
      await service.event('media_selected', {
        'source': 'photos',
        'file_count': 100000,
      });
      expect((calls.last.arguments as Map)['parameters'], {
        'source': 'photos',
        'file_count': 100000,
      });
      service.dispose();
    },
  );
  test(
    'error reports keep no message, path, address or pairing secret',
    () async {
      final service = AppServices(android: true);
      await service.initialize();
      // Opted out: neither errors nor events cross the channel.
      await service.recordError(
        FileSystemExceptionForTest(),
        StackTrace.fromString('#0 App.transfer (package:airlink/a.dart:1:1)'),
      );
      expect(calls.where((c) => c.method == 'recordError'), isEmpty);
      await service.setDiagnostics(true);
      await service.recordError(
        FileSystemExceptionForTest(),
        StackTrace.fromString(
          'Could not read /private-photo/personal.jpg from 192.168.1.9\n'
          '#0 App.transfer (package:airlink/controller.dart:5:1)\n'
          '#1 main (file:///home/user/private-photo/personal.jpg:1:1)\n'
          '#2 C:\\Users\\user\\secret.dart (dart:core/errors.dart:2:2)\n'
          '#3 App.pair (package:airlink/a.dart:3:3) token=pairing-secret',
        ),
      );
      final sent = calls.last.arguments.toString();
      expect(sent, contains('package:airlink/controller.dart:5:1'));
      for (final private in [
        'private-photo',
        'personal.jpg',
        '192.168.1.9',
        'pairing-secret',
        'C:',
        'file://',
      ]) {
        expect(sent, isNot(contains(private)), reason: private);
      }
      // Turning diagnostics off again closes both gates immediately.
      await service.setDiagnostics(false);
      final before = calls.length;
      await service.event('transfer_started', {'file_count': 1});
      await service.recordError(
        FileSystemExceptionForTest(),
        StackTrace.fromString('#0 App.transfer (package:airlink/a.dart:1:1)'),
      );
      expect(calls.length, before);
      service.dispose();
    },
  );
  test(
    'update notifications do not enable diagnostics; size stays a bucket',
    () async {
      final service = AppServices(android: true);
      await service.initialize();
      await service.setUpdates(true);
      expect(service.updates, isTrue);
      expect(service.diagnostics, isFalse);
      final before = calls.length;
      await service.event('transfer_started', {'file_count': 1});
      expect(calls.length, before);
      expect(AppServices.sizeBucket(0), 'small');
      expect(AppServices.sizeBucket(10 * 1024 * 1024 - 1), 'small');
      expect(AppServices.sizeBucket(10 * 1024 * 1024), 'medium');
      expect(AppServices.sizeBucket(1024 * 1024 * 1024), 'large');
      service.dispose();
    },
  );
}

class FileSystemExceptionForTest implements Exception {
  @override
  String toString() => 'Could not read /private-photo/personal.jpg';
}
