import 'dart:convert';

import 'package:airlink/app_bundle.dart';
import 'package:airlink_core/airlink_core.dart';
import 'package:flutter_test/flutter_test.dart';

ApkPart part(String fileName, {bool base = false}) => ApkPart(
  path: '/data/app/example/$fileName',
  fileName: fileName,
  size: 1024,
  isBase: base,
);

void main() {
  final splits = [
    part('base.apk', base: true),
    part('split_config.arm64_v8a.apk'),
    part('split_config.xxhdpi.apk'),
    part('split_config.ar.apk'),
    part('split_feature_camera.apk'),
  ];

  test('a split set keeps real part names in one identified folder', () {
    final paths = splitApkPaths('Camera', 'com.example.camera', splits);
    expect(paths, [
      'Camera (com.example.camera) (split APK)/base.apk',
      'Camera (com.example.camera) (split APK)/split_config.arm64_v8a.apk',
      'Camera (com.example.camera) (split APK)/split_config.xxhdpi.apk',
      'Camera (com.example.camera) (split APK)/split_config.ar.apk',
      'Camera (com.example.camera) (split APK)/split_feature_camera.apk',
      'Camera (com.example.camera) (split APK)/INSTALL.txt',
    ]);
    // Every path must survive the transfer core unchanged: no traversal, no
    // reserved names, no rewriting between sender and receiver.
    for (final path in paths) {
      expect(safeRelativePath(path), path);
    }
  });

  test('same labels from different packages cannot merge', () {
    expect(
      splitApkFolder('Notes', 'com.one.notes'),
      isNot(splitApkFolder('Notes', 'com.two.notes')),
    );
    expect(splitApkFolder('Notes', '../../etc'), 'Notes (split APK)');
    expect(splitApkFolder('Notes', null), 'Notes (split APK)');
  });

  test('hostile labels and part names stay one safe component', () {
    final paths =
        splitApkPaths('  ../..\\Evil: "App"?*  ', 'com.example.evil', [
          part('whatever.apk', base: true),
          part('../../split_config.arm64_v8a.apk'),
          part(r'..\..\windows.apk'),
          part('not-an-apk.txt'),
          part('.apk'),
          part('CON.apk'),
        ]);
    for (final path in paths) {
      expect(safeRelativePath(path), path);
      expect(path.split('/'), hasLength(2));
      expect(path, isNot(contains('..')));
    }
    expect(paths.first, endsWith('/base.apk'));
    expect(paths[1], endsWith('/split_config.arm64_v8a.apk'));
    expect(paths[2], endsWith('/windows.apk'));
    expect(paths[3], endsWith('/split-1.apk'));
    expect(paths[4], endsWith('/split-2.apk'));
    expect(paths[5], endsWith('/CON_.apk'));
  });

  test('colliding part names never overwrite another part', () {
    final names = apkPartNames([
      part('base.apk', base: true),
      part('split_config.ar.apk'),
      part('SPLIT_CONFIG.AR.apk'),
      part('base.apk'),
    ]);
    expect(names, [
      'base.apk',
      'split_config.ar.apk',
      'SPLIT_CONFIG.AR-2.apk',
      'base-2.apk',
    ]);
    expect(names.map((name) => name.toLowerCase()).toSet(), hasLength(4));
  });

  test('long Unicode labels fit receiver filesystem limits', () {
    final folder = splitApkFolder(
      'تطبيق الكاميرا الاحترافي جدًا ' * 12,
      'com.example.${'a' * 100}',
    );
    expect(utf8.encode(folder).length, lessThanOrEqualTo(220));
    expect(safeRelativePath('$folder/base.apk'), '$folder/base.apk');
    expect(singleApkName(''), 'App.apk');
    expect(singleApkName('Notes... '), 'Notes.apk');
    expect(safeRelativePath(singleApkName('A/B\\C')), 'A B C.apk');
  });

  test('install notes state the limits in both languages', () {
    final notes = splitApkInstallNotes(
      'Camera',
      'com.example.camera',
      apkPartNames(splits),
    );
    expect(notes, contains('com.example.camera'));
    expect(notes, contains('split_config.arm64_v8a.apk'));
    expect(notes, contains('no single APK to tap'));
    expect(notes, contains('adb install-multiple'));
    expect(notes, contains('may not\n  match this device'));
    expect(notes, contains('لا يوجد ملف APK واحد'));
    expect(notes, isNot(contains('/data/app')));
  });
}
