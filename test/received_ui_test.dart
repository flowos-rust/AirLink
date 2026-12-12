import 'package:airlink/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('received files, history and the receive limit are shown', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const AirLinkApp(initialize: false));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Activity').last);
    await tester.pumpAndSettle();
    expect(find.text('Received files'), findsOneWidget);
    expect(find.text('Saved in the AirLink Received folder:'), findsOneWidget);
    expect(find.text('Transfer history'), findsOneWidget);
    expect(
      find.text('Kept only on this device, newest first.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    expect(find.text('Unfinished-transfer limit'), findsOneWidget);
    expect(find.text('20 GiB'), findsOneWidget);
    expect(find.text('View 0 received files'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip('العربية / English'));
    await tester.pumpAndSettle();
    expect(find.text('حد النقل غير المكتمل'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
