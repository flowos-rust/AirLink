import 'dart:io';

import 'package:airlink/controller.dart';
import 'package:airlink/local_data.dart';
import 'package:airlink_core/airlink_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('settings', () {
    test('older settings.json keeps its language and the old limit', () {
      final settings = AirLinkSettings.fromJson({'language': 'ar'});
      expect(settings.arabic, isTrue);
      expect(settings.receiveQuotaBytes, 20 * gib);
    });

    test('language and receive limit survive each other', () async {
      final controller = AirLinkController();
      addTearDown(controller.dispose);
      await controller.setReceiveQuotaBytes(50 * gib);
      await controller.toggleLanguage();
      expect(controller.settings.toJson(), {
        'language': 'ar',
        'receiveQuotaBytes': 50 * gib,
      });
      await controller.setReceiveQuotaBytes(10 * gib);
      expect(controller.arabic, isTrue);
      expect(
        AirLinkSettings.fromJson(
          controller.settings.toJson(),
        ).receiveQuotaBytes,
        10 * gib,
      );
    });

    test('unusable limits fall back instead of reserving disk', () {
      for (final value in [0, -1, '50', null]) {
        expect(
          AirLinkSettings.fromJson({
            'language': 'en',
            'receiveQuotaBytes': value,
          }).receiveQuotaBytes,
          defaultReceiveQuotaBytes,
          reason: '$value',
        );
      }
      // A positive hand-edited value is clamped to the core bounds, and
      // the short-lived duplicate key is read once.
      expect(
        AirLinkSettings.fromJson({
          'receiveQuotaBytes': 12345,
        }).receiveQuotaBytes,
        minReceiveQuotaBytes,
      );
      expect(
        AirLinkSettings.fromJson({
          'receiveLimitBytes': 50 * gib,
        }).receiveQuotaBytes,
        50 * gib,
      );
      expect(AirLinkSettings.fromJson('damaged').arabic, isFalse);
      expect(AirLinkSettings.fromJson(null).receiveQuotaBytes, 20 * gib);
    });

    test('a quota inside the core bounds is kept as chosen', () async {
      final controller = AirLinkController();
      addTearDown(controller.dispose);
      await controller.setReceiveQuotaBytes(7 * gib);
      expect(controller.settings.receiveQuotaBytes, 7 * gib);
      await controller.setReceiveQuotaBytes(1);
      expect(controller.receiveQuotaBytes, minReceiveQuotaBytes);
    });

    test('a quota change applies to the running store immediately', () async {
      final root = await Directory.systemTemp.createTemp('airlink-ui');
      addTearDown(() => root.delete(recursive: true));
      final controller = AirLinkController()
        ..store = TransferStore(root, quota: 20 * gib);
      addTearDown(controller.dispose);
      expect(controller.store!.quota, 20 * gib);
      await controller.setReceiveQuotaBytes(50 * gib);
      expect(controller.receiveQuotaBytes, 50 * gib);
      expect(controller.store!.quota, 50 * gib);
    });
  });

  group('history', () {
    test('older entries load, damaged ones are dropped, newest first', () {
      final entries = TransferHistoryEntry.parseList([
        {
          'name': 'old.txt',
          'direction': 'received',
          'path': '/r/old.txt',
          'time': '2026-12-01T10:00:00.000',
        },
        {
          'name': 'new.txt',
          'direction': 'sent',
          'path': '/r/new.txt',
          'time': '2026-12-12T10:00:00.000',
          'size': 2048,
          'peer': 'Phone',
        },
        {'name': 'broken'},
        {
          'name': 'x',
          'direction': 'sideways',
          'path': '/r/x',
          'time': '2026-12-12T10:00:00.000',
        },
        {
          'name': 'y',
          'direction': 'sent',
          'path': '/r/y',
          'time': 'not a date',
        },
        'nonsense',
      ]);
      expect(entries.map((e) => e.name), ['new.txt', 'old.txt']);
      expect(entries.first.size, 2048);
      expect(entries.first.peer, 'Phone');
      expect(entries.last.size, isNull);
      expect(entries.last.received, isTrue);
      expect(TransferHistoryEntry.parseList({'not': 'a list'}), isEmpty);
    });

    test('capped, and round-trips through JSON', () {
      final entries = TransferHistoryEntry.parseList([
        for (var i = 0; i < 250; i++)
          {
            'name': '$i.txt',
            'direction': 'received',
            'path': '/r/$i.txt',
            'time': DateTime(2026).add(Duration(minutes: i)).toIso8601String(),
            'size': i,
          },
      ]);
      expect(entries, hasLength(TransferHistoryEntry.maxEntries));
      expect(entries.first.name, '249.txt');
      final again = TransferHistoryEntry.fromJson(entries.first.toJson())!;
      expect(again.name, '249.txt');
      expect(again.size, 249);
      expect(again.time, entries.first.time);
    });

    test('clearing history leaves received files alone', () async {
      final controller = AirLinkController();
      addTearDown(controller.dispose);
      await controller.record('a.txt', 'sent', '/r/a.txt', size: 3);
      expect(controller.history, hasLength(1));
      await controller.clearHistory();
      expect(controller.history, isEmpty);
    });

    test('time is readable local time', () {
      expect(
        formatHistoryTime(DateTime(2026, 12, 2, 3, 4)),
        '2026-12-02 03:04',
      );
    });
  });

  test('received files list finished files, not partial chunks', () async {
    final root = await Directory.systemTemp.createTemp('airlink-ui');
    addTearDown(() => root.delete(recursive: true));
    await File(p.join(root.path, 'photo.jpg')).writeAsString('abc');
    await Directory(p.join(root.path, 'Trip')).create();
    await File(p.join(root.path, 'Trip', 'clip.mp4')).writeAsString('abcdef');
    final partial = Directory(p.join(root.path, '.airlink-partials', 'id'));
    await partial.create(recursive: true);
    await File(p.join(partial.path, '0.chunk')).writeAsString('x');

    final controller = AirLinkController()..store = TransferStore(root);
    addTearDown(controller.dispose);
    await controller.refreshReceivedFiles();
    expect(controller.receivedFiles.map((f) => f.relativePath).toSet(), {
      'photo.jpg',
      'Trip/clip.mp4',
    });
    expect(
      controller.receivedFiles
          .firstWhere((f) => f.relativePath == 'Trip/clip.mp4')
          .size,
      6,
    );

    await File(p.join(root.path, 'photo.jpg')).delete();
    await controller.refreshReceivedFiles();
    expect(controller.receivedFiles, hasLength(1));
  });
}
