import 'package:airlink/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('phone navigation, bilingual interface and no paid tier', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const AirLinkApp(initialize: false));
    await tester.pumpAndSettle();
    expect(find.text('AirLink 1.3.0'), findsOneWidget);
    expect(find.text('العربية'), findsOneWidget);
    expect(find.text('Send files'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Send').last);
    await tester.pumpAndSettle();
    expect(find.text('Add folder'), findsOneWidget);
    await tester.tap(find.text('Receive').last);
    await tester.pumpAndSettle();
    expect(find.text('Start receiving'), findsOneWidget);
    await tester.tap(find.text('Activity').last);
    await tester.pumpAndSettle();
    expect(find.text('Transfer history'), findsOneWidget);
    await tester.tap(find.byTooltip('العربية / English'));
    await tester.pumpAndSettle();
    expect(find.text('سجل النقل'), findsOneWidget);
    expect(find.text('English'), findsOneWidget);
    expect(
      Directionality.of(tester.element(find.text('سجل النقل'))),
      TextDirection.rtl,
    );
    expect(tester.takeException(), isNull);
  });
  testWidgets('desktop rail and compact accessibility layout do not overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const AirLinkApp(initialize: false));
    await tester.pumpAndSettle();
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(320, 568);
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
