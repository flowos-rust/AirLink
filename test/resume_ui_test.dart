import 'package:airlink/controller.dart';
import 'package:airlink/local_data.dart';
import 'package:airlink/main.dart';
import 'package:airlink_core/airlink_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

FileOffer offer(String name, String seed) =>
    FileOffer(name: name, size: 2048, digest: seed * 64);

void main() {
  testWidgets('stored queues offer fresh-QR resume, not auto-resume', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = AirLinkController()
      ..tab = 3
      ..resumeQueues = [
        ResumeQueue.create(
          kind: ResumeQueueKind.outgoing,
          peerName: 'Phone',
          items: [
            ResumeQueueItem(
              offer: offer('done.txt', 'a'),
              sourcePath: '/tmp/done.txt',
              state: ResumeItemState.complete,
            ),
            ResumeQueueItem(
              offer: offer('left.txt', 'b'),
              sourcePath: '/tmp/left.txt',
            ),
          ],
        ),
        ResumeQueue.create(
          kind: ResumeQueueKind.incoming,
          peerName: 'Laptop',
          items: [ResumeQueueItem(offer: offer('incoming.txt', 'c'))],
        ),
      ];
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: controller,
        builder: (_, _) =>
            MaterialApp(home: AirLinkHome(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Unfinished transfers'), findsOneWidget);
    expect(find.textContaining('1 pending · 1 completed'), findsOneWidget);
    expect(find.text('Scan fresh QR to resume'), findsOneWidget);
    expect(find.textContaining('Ask the sender to scan'), findsOneWidget);
    expect(find.text('Show receiver QR'), findsOneWidget);
    expect(find.text('Forget queue'), findsNWidgets(2));
    expect(tester.takeException(), isNull);

    controller.settings = const AirLinkSettings(arabic: true);
    controller.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('عمليات نقل غير مكتملة'), findsOneWidget);
    expect(find.text('مسح QR جديد للاستئناف'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
