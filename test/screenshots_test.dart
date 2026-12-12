import 'dart:io';
import 'dart:ui' as ui;
import 'package:airlink/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('export rendered phone and desktop screens', (tester) async {
    final output = Platform.environment['AIRLINK_SCREENSHOT_DIR'];
    if (output == null) return;
    await tester.runAsync(() async {
      await Directory(output).create(recursive: true);
      // ';'-separated font files, so CI can supply Latin and Arabic faces
      // (for example Noto Sans and Noto Sans Arabic); a Windows checkout
      // keeps its previous Segoe UI default. Without a real font Flutter
      // tests render placeholder boxes, so never publish such an export.
      final configured = Platform.environment['AIRLINK_SCREENSHOT_FONTS'];
      final paths = configured == null || configured.isEmpty
          ? [r'C:\Windows\Fonts\segoeui.ttf']
          : configured.split(';').where((path) => path.isNotEmpty).toList();
      final loader = FontLoader('Roboto');
      var loaded = 0;
      for (final path in paths) {
        final font = File(path);
        if (!await font.exists()) continue;
        loader.addFont(
          Future.value(ByteData.sublistView(await font.readAsBytes())),
        );
        loaded++;
      }
      if (configured != null && configured.isNotEmpty && loaded == 0) {
        throw StateError('No AIRLINK_SCREENSHOT_FONTS file exists');
      }
      if (loaded > 0) await loader.load();
      // Do not load an icon font. AirLink icons must render from SVG alone.
    });
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final key = GlobalKey();
    Future<void> capture(String name) async {
      await tester.pumpAndSettle();
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 1);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        final png = bytes!.buffer.asUint8List();
        // Fail rather than hand the project page an empty/truncated image.
        if (png.length < 8 ||
            png[0] != 0x89 ||
            png[1] != 0x50 ||
            png[2] != 0x4E ||
            png[3] != 0x47) {
          throw StateError('$name did not render as a PNG');
        }
        await File('$output/$name.png').writeAsBytes(png, flush: true);
        image.dispose();
      });
    }

    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpWidget(
      RepaintBoundary(key: key, child: const AirLinkApp(initialize: false)),
    );
    await tester.runAsync(
      () => precacheImage(
        const AssetImage('assets/airlink-icon.png'),
        tester.element(find.byType(AirLinkHome)),
      ),
    );
    await capture('AirLink-phone-en');
    await tester.tap(find.byTooltip('العربية / English'));
    await capture('AirLink-phone-ar');
    tester.view.physicalSize = const Size(1280, 900);
    await capture('AirLink-desktop-ar');
    expect(tester.takeException(), isNull);
  });
}
