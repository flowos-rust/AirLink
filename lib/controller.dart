import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:airlink_core/airlink_core.dart';
import 'package:disk_space_2/disk_space_2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:nsd/nsd.dart' as nsd;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'app_services.dart';
import 'file_actions.dart';
import 'hotspot.dart';
import 'native_transfer.dart';
import 'local_data.dart';
import 'transfer_foreground.dart';

/// Visible build stamp, shown on Home/Receive/Settings so both
/// devices can confirm they run the same new build. Keep in step
/// with pubspec.yaml version.
const appVersion = '1.3.2';

enum HotspotState { idle, starting, ready, failed }

/// Android reports its hostname as "localhost", which read like the
/// transfer was looping back to the same phone. It is only a label;
/// show a real device label plus the peer address instead.
String deviceDisplayName(String raw, [String? address]) {
  final name = raw.trim();
  final label = name.isEmpty || name.toLowerCase() == 'localhost'
      ? 'AirLink'
      : name;
  return address == null || address.isEmpty ? label : '$label · $address';
}

class AirLinkController extends ChangeNotifier {
  AirLinkController({TransferForeground? foreground})
    : foreground = foreground ?? TransferForeground();

  /// Android keep-alive/progress notification; a no-op elsewhere. The
  /// transfer engine stays here, so nothing below changes behaviour when
  /// the system refuses or ends the service.
  final TransferForeground foreground;
  AirLinkServer? server;
  AirLinkClient? client;
  TransferStore? store;
  nsd.Discovery? discovery;
  nsd.Registration? registration;
  final selected = <SharedFile>[];
  final history = <TransferHistoryEntry>[];

  /// Files currently in the received folder, newest first. Refreshed on
  /// start, after each received file and when Activity is opened, so a file
  /// deleted outside AirLink disappears instead of offering a dead action.
  List<ReceivedFile> receivedFiles = [];
  AirLinkSettings settings = const AirLinkSettings();
  List<FileOffer> remoteFiles = [];
  List<String> addresses = [];
  File? _historyFile;
  File? _settingsFile;
  TransferProgress? progress;
  IncomingTransfer? incoming;
  Timer? _incomingRefresh;
  ResumeQueueStore? _resumeStore;
  String? _incomingSignature;

  /// Unfinished queues remembered across an app kill or restart, newest
  /// activity last. Metadata only: no QR secret, code or session token is
  /// ever stored, so an outgoing or download queue can move again only
  /// after a fresh QR pairing, and an incoming queue
  /// only when its sender re-pairs and re-announces it. See [resumeQueue],
  /// [resumeQueueWithQr] and [cancelResumeQueue].
  List<ResumeQueue> resumeQueues = [];

  /// Temporary receive allowance in bytes, as chosen by the user. It counts
  /// unfinished payload twice, because verification briefly needs a second
  /// copy. Offer `receiveQuotaChoicesBytes` and call
  /// [setReceiveQuotaBytes]; real free space is still checked separately.
  int get receiveQuotaBytes => settings.receiveQuotaBytes;

  bool busy = false, starting = false, ready = false;

  /// Receiver hotspot created for pairing, when Android allowed it.
  /// Its credentials ride in the QR; null means shared-Wi-Fi pairing.
  HotspotInfo? hotspotInfo;
  HotspotState hotspotState = HotspotState.idle;

  /// Whether Android already granted the hotspot permission. Shown on
  /// Receive so "no dialog appeared" reads as already-granted, never
  /// as the app silently skipping the request. Null = still checking.
  bool? hotspotPermissionGranted;

  /// User turned the system hotspot on manually (app creation failed
  /// or was refused) and confirmed it. Only then may the QR show;
  /// its credentials are the system ones the sender joins manually.
  bool manualHotspotConfirmed = false;

  bool get qrVisible => hotspotQrVisible(
    appHotspotReady: hotspotState == HotspotState.ready,
    manualConfirmed: manualHotspotConfirmed,
  );

  bool _manualSettingsPending = false;
  String? manualHotspotAddress;

  /// Opens system hotspot settings and arms return detection: when
  /// the user activates it there and comes back, onAppResumed
  /// verifies the real AP state instead of trusting a tap.
  Future<void> openManualHotspotSettings() async {
    _manualSettingsPending = true;
    status(
      tr(
        'Turn the hotspot on in system settings, then return here.',
        'شغّل نقطة الاتصال من إعدادات النظام، وبعدين ارجع لهون.',
      ),
    );
    await FileActions.openHotspotSettings();
  }

  Future<void> onAppResumed() async {
    if (!_manualSettingsPending || tab != 2) return;
    _manualSettingsPending = false;
    await verifyManualHotspot();
  }

  /// Polls briefly (max ~5 s) for the AP interface after returning
  /// from settings. Found: QR refreshes with that address at once.
  /// Not found: honest Arabic failure, no false ready, no long wait.
  Future<void> verifyManualHotspot() async {
    hotspotState = HotspotState.starting;
    notifyListeners();
    String? address;
    for (var i = 0; i < 10 && address == null; i++) {
      address = await Hotspot.detectAddress();
      if (address == null) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
    if (address == null) {
      manualHotspotConfirmed = false;
      hotspotState = HotspotState.failed;
      hotspotFailure = tr(
        'Hotspot is not actually on. Turn it on in system settings and return, or try creating it here.',
        'نقطة الاتصال مش شغالة فعلياً. شغّلها من إعدادات النظام وارجع، أو جرّب إنشاءها من هون.',
      );
      needsNetworkHelp = true;
      status(hotspotFailure!);
      notifyListeners();
      return;
    }
    manualHotspotAddress = address;
    manualHotspotConfirmed = true;
    hotspotState = HotspotState.idle;
    needsNetworkHelp = false;
    await refreshQr(rotate: false);
    addresses = [address, ...addresses.where((a) => a != address)];
    status(
      tr(
        'Hotspot is on ($address). The sender joins it, then scans the QR.',
        'نقطة الاتصال شغالة ($address). المرسِل بيتصل عليها وبعدين بيمسح QR.',
      ),
    );
    notifyListeners();
  }

  void confirmManualHotspot() => unawaited(verifyManualHotspot());

  /// Exact Arabic reason the hotspot could not start, when failed.
  String? hotspotFailure;
  bool get hotspotFailed => hotspotState == HotspotState.failed;

  /// Sender side: this device joined the receiver's hotspot and the
  /// process is bound to it. Released after a completed transfer or
  /// on disconnect so the phone returns to its normal network.
  bool _joinedHotspot = false;

  /// Per-file outgoing progress while several files move at once,
  /// keyed by offer id. [progress] stays the aggregate for the bar.
  final Map<String, TransferProgress> fileProgress = {};

  /// Set when a connection failure suggests there is no shared local
  /// network (no hotspot/Wi-Fi), so the UI can show hotspot guidance.
  bool needsNetworkHelp = false;
  bool get arabic => settings.arabic;
  int tab = 0;
  String _message = '', peerName = '';
  final Map<String, (String, String)> _translations = {};
  String get message {
    final pair = _translations[_message];
    return pair == null ? _message : (arabic ? pair.$2 : pair.$1);
  }

  set message(String value) => _message = value;
  bool _disposed = false;
  Future<bool> Function(String) approvePair = (_) async => false;
  String tr(String en, String ar) {
    if (_translations.length > 2000) _translations.clear();
    _translations[en] = (en, ar);
    _translations[ar] = (en, ar);
    return arabic ? ar : en;
  }

  /// The single settings writer, so changing the language cannot drop the
  /// receive allowance, or the other way round.
  Future<void> _saveSettings() async {
    try {
      await _settingsFile?.writeAsString(
        jsonEncode(settings.toJson()),
        flush: true,
      );
    } catch (_) {}
  }

  Future<void> toggleLanguage() async {
    settings = settings.copyWith(arabic: !arabic);
    notifyListeners();
    await _saveSettings();
  }

  /// Sets and remembers the temporary receive allowance. Values outside
  /// `minReceiveQuotaBytes`..`maxReceiveQuotaBytes` are clamped rather than
  /// rejected. It is applied to the running [TransferStore] immediately
  /// and governs the next newly prepared file, including in this run;
  /// lowering it never deletes or refuses partials already on disk, and it
  /// is not a payment or account limit.
  Future<void> setReceiveQuotaBytes(int bytes) async {
    final quota = clampReceiveQuotaBytes(bytes);
    settings = settings.copyWith(receiveQuotaBytes: quota);
    store?.quota = quota;
    notifyListeners();
    await _saveSettings();
  }

  String describeError(Object error) {
    debugPrint('AirLink: $error');
    final text = error.toString().toLowerCase();
    if (error is TransferCancelled) {
      return tr(
        'Paused. Send or download the same file to resume.',
        'متوقف مؤقتًا. أرسل أو نزّل نفس الملف للاستئناف.',
      );
    }
    if (error is HandshakeException || text.contains('certificate')) {
      return tr(
        'The receiver certificate does not match the QR. Refresh the QR on the receiver and scan again.',
        'شهادة المستقبِل لا تطابق الرمز. جدّد رمز QR على المستقبِل وامسحه مجددًا.',
      );
    }
    if (text.contains('qr token mismatch') || text.contains('qr expired')) {
      return tr(
        'This QR is stale. Refresh the QR on the receiver and scan the fresh one; no approval is needed.',
        'هاد الرمز قديم. جدّد رمز QR على المستقبِل وامسح الرمز الجديد، وما في موافقة.',
      );
    }
    if (text.contains('expired code') || text.contains('incorrect')) {
      return tr(
        'The receiver QR or browser code expired. Refresh the QR on the receiver.',
        'رمز المستقبِل أو رمز المتصفح غير صالح أو منتهي. جدّد رمز QR على المستقبِل.',
      );
    }
    if (text.contains('declined')) {
      return tr(
        'Pairing was declined on the other device.',
        'تم رفض الاقتران على الجهاز الآخر.',
      );
    }
    if (text.contains('storage') ||
        text.contains('free space') ||
        error is FileSystemException) {
      return tr(
        'Storage is unavailable or insufficient. Free space and retry.',
        'التخزين غير متاح أو المساحة غير كافية. أفرغ مساحة ثم أعد المحاولة.',
      );
    }
    if (text.contains('sha-256')) {
      return tr(
        'File verification failed. Retry to resend the damaged parts.',
        'فشل التحقق من الملف. أعد المحاولة لإرسال الأجزاء التالفة.',
      );
    }
    if (text.contains('folder') || text.contains('10,000')) {
      return tr(
        'This folder cannot be read here. Choose smaller folders or individual files.',
        'يتعذر قراءة هذا المجلد هنا. اختر مجلدات أصغر أو ملفات منفردة.',
      );
    }
    if (error is FormatException) {
      return tr(
        'Check the full HTTPS link and the selected file names.',
        'تحقق من رابط HTTPS الكامل وأسماء الملفات المختارة.',
      );
    }
    if (error is SocketException ||
        error is TimeoutException ||
        error is HttpException) {
      needsNetworkHelp = true;
      return tr(
        'Cannot reach the other device. AirLink needs a shared local network: turn on the hotspot on the receiver, connect this device to it (or join the same Wi-Fi), then retry to resume.',
        'ما قدرت أوصل للجهاز التاني. AirLink بده شبكة محلية مشتركة: شغّل نقطة الاتصال (الهوت سبوت) على جهاز الاستقبال، وصّل هاد الجهاز عليها (أو على نفس شبكة Wi-Fi)، وبعدين أعد المحاولة للاستئناف.',
      );
    }
    return tr(
      'The operation could not finish. Check the connection and storage, then retry.',
      'تعذر إكمال العملية. تحقق من الاتصال والتخزين ثم أعد المحاولة.',
    );
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  void status(String s) {
    message = s;
    notifyListeners();
  }

  void go(int value) {
    if (value == 2 &&
        server != null &&
        DateTime.now().isAfter(server!.codeExpires)) {
      server!.rotateCode();
    }
    tab = value;
    const screens = ['home', 'send', 'receive', 'activity', 'settings'];
    if (value >= 0 && value < screens.length) {
      unawaited(
        AppServices.instance.event('screen_view', {
          'screen_name': screens[value],
          'language': arabic ? 'ar' : 'en',
        }),
      );
    }
    notifyListeners();
    if (value == 2) {
      // Entering Receive always drives the hotspot, even when the
      // server is still starting: before, tapping Receive before
      // host() finished meant the permission was never requested.
      // Hotspot creation does not depend on the server, so drive it
      // immediately in parallel: chaining it behind host() meant a
      // slow or failed host start silently skipped the permission
      // request altogether.
      // Consent first: entering Receive shows the agree page and the
      // permission state; the hotspot is created only when the user
      // presses موافق/Agree there. Nothing starts silently.
      unawaited(refreshHotspotPermission());
      unawaited(host());
      unawaited(refreshQr(rotate: false));
    }
    if (value != 2) {
      manualHotspotConfirmed = false;
      unawaited(_stopHotspotIfIdle());
    }
    if (value == 3) {
      unawaited(refreshReceivedFiles());
      unawaited(refreshResumeQueues());
    }
  }

  String get link => server == null || addresses.isEmpty
      ? ''
      : 'https://${addresses.first}:${server!.port}/#${server!.identity.fingerprint}';
  String get pairingQr => server == null
      ? ''
      : PairingQr(
          addresses: addresses.where(PairingQr.isLocalAddress).toList(),
          port: server!.port,
          fingerprint: server!.identity.fingerprint,
          secret: server!.qrSecret,
          expires: server!.codeExpires,
          hotspotSsid: hotspotInfo?.ssid,
          hotspotPassphrase: hotspotInfo?.passphrase,
        ).encode();

  /// Creates the receiver hotspot so the sender needs no shared
  /// Wi-Fi: Android asks for the nearby-devices (or older location)
  /// permission, then the QR carries the hotspot credentials and the
  /// scanning phone joins by itself. Failure is not fatal: pairing
  /// falls back to a shared Wi-Fi or a manually enabled hotspot,
  /// with the guidance card explaining exactly that.
  Future<void> refreshHotspotPermission() async {
    hotspotPermissionGranted = await Hotspot.permissionGranted();
    notifyListeners();
  }

  Future<void> ensureHotspot() async {
    if (!Hotspot.supported ||
        hotspotInfo != null ||
        hotspotState == HotspotState.starting) {
      return;
    }
    hotspotState = HotspotState.starting;
    hotspotFailure = null;
    notifyListeners();
    hotspotPermissionGranted = await Hotspot.permissionGranted();
    status(
      hotspotPermissionGranted == true
          ? tr(
              'Hotspot permission already granted. Creating a hotspot for the sender…',
              'صلاحية نقطة الاتصال ممنوحة أصلاً. جارٍ إنشاء نقطة اتصال للمرسِل…',
            )
          : tr(
              'Creating a hotspot for the sender… Android will ask for the nearby-devices permission; allow it so AirLink can create the hotspot.',
              'جارٍ إنشاء نقطة اتصال للمرسِل… أندرويد رح يطلب صلاحية الأجهزة القريبة، اسمح فيها حتى يقدر AirLink ينشئ النقطة.',
            ),
    );
    final result = await Hotspot.start();
    hotspotPermissionGranted = await Hotspot.permissionGranted();
    if (!result.ok) {
      hotspotState = HotspotState.failed;
      hotspotFailure = hotspotFailureArabic(result.failure, result.reason);
      needsNetworkHelp = true;
      status(hotspotFailure!);
      notifyListeners();
      return;
    }
    // Never false-ready: the native side verified an AP interface
    // address; without it this is a failure with the manual route,
    // however long activation took or what the callback claimed.
    if (result.info!.address == null) {
      hotspotState = HotspotState.failed;
      hotspotFailure = hotspotFailureArabic('unverified', null);
      needsNetworkHelp = true;
      await Hotspot.stop();
      status(hotspotFailure!);
      notifyListeners();
      return;
    }
    hotspotInfo = result.info;
    hotspotState = HotspotState.ready;
    needsNetworkHelp = false;
    await refreshQr(rotate: false);
    addresses = [
      result.info!.address!,
      ...addresses.where((a) => a != result.info!.address),
    ];
    notifyListeners();
    status(
      tr(
        'Hotspot ready${result.info!.band == null ? '' : ' (${result.info!.band})'}. The sender scans the QR and connects by itself.',
        'نقطة الاتصال جاهزة${result.info!.band == null ? '' : ' (${result.info!.band})'}. المرسِل يمسح رمز QR وبيتصل لحاله.',
      ),
    );
    notifyListeners();
  }

  /// Stops the receiver hotspot when it is no longer needed: leaving
  /// receive mode with nothing incoming, or after a completed batch
  /// while the user is elsewhere. An active or paused incoming
  /// transfer keeps it, because the sender is connected through it.
  Future<void> _stopHotspotIfIdle() async {
    if (hotspotInfo == null || tab == 2) return;
    final status = incoming?.status;
    if (status == IncomingBatchStatus.receiving ||
        status == IncomingBatchStatus.paused) {
      return;
    }
    hotspotInfo = null;
    hotspotState = HotspotState.idle;
    await Hotspot.stop();
    notifyListeners();
  }

  Future<void> refreshQr({bool rotate = true}) async {
    final receiver = server;
    if (receiver == null) return;
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      addresses = interfaces
          .expand((i) => i.addresses)
          .where((a) => !a.isLoopback && PairingQr.isLocalAddress(a.address))
          .map((a) => a.address)
          .toSet()
          .toList();
      if (!identical(receiver, server)) return;
      if (addresses.isEmpty) {
        addresses = ['127.0.0.1'];
        needsNetworkHelp = true;
      }
      if (rotate || DateTime.now().isAfter(receiver.codeExpires)) {
        receiver.rotateCode();
      }
      notifyListeners();
    } catch (e) {
      status(describeError(e));
    }
  }

  /// Selection is instant: every file is listed and sendable at
  /// once with a pending digest, and hashing runs in the background
  /// (one at a time, so hashing never fights the transfer for IO) Nothing waits for a
  /// full-file hash before the first chunk can move; an upload that
  /// starts early awaits the same future only at finish.
  Future<void> _shareAll(List<(File, String)> files) async {
    final added = <SharedFile>[];
    for (final (file, name) in files) {
      final item = SharedFile(
        FileOffer(
          name: name,
          size: await file.length(),
          digest: '',
          id: randomOfferId(),
        ),
        file,
      );
      selected.removeWhere(
        (f) => f.offer.name == name && f.offer.size == item.offer.size,
      );
      selected.add(item);
      server!.shared[item.offer.id] = item;
      added.add(item);
    }
    notifyListeners();
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < added.length) {
        final item = added[cursor++];
        final future = hashFile(item.file.path);
        item.digestFuture = future;
        try {
          final digest = await future;
          if (!item.sending) {
            // Nothing moved yet: switch to the content-addressed id
            // so resume reuses chunks from an earlier attempt.
            server!.shared.remove(item.offer.id);
            item.offer = item.offer.withDigest(digest, contentAddressed: true);
            server!.shared[item.offer.id] = item;
          } else {
            item.offer = item.offer.withDigest(digest);
            // Alias under the content-addressed id so downloads of
            // the same file still resolve after the digest lands.
            server!.shared[item.offer
                    .withDigest(digest, contentAddressed: true)
                    .id] =
                item;
          }
          notifyListeners();
        } catch (_) {
          // The upload path hashes again and reports the real error.
          item.digestFuture = null;
        }
      }
    }

    unawaited(
      Future.wait([for (var i = 0; i < 1 && i < added.length; i++) worker()]),
    );
  }

  /// Scan means go: join the receiver hotspot from the QR (Android
  /// shows its one-time system connect dialog), pair with the QR
  /// secret — no approval tap on the receiver — and return ready to
  /// send. [fetchCatalog] is skipped when files are already selected,
  /// because the catalog round trip only delays the first chunk.
  Future<void> connectQr(String payload, {bool fetchCatalog = true}) async {
    final qr = PairingQr.parse(payload, checkExpiry: false);
    status(tr('Connecting and starting…', 'جارٍ الاتصال والبدء…'));
    final candidates = <String>{
      ...qr.addresses,
      if (qr.hasHotspot) ...['192.168.43.1', '192.168.49.1'],
    };
    // Already on a shared network? Pair at once and never trigger
    // Android's hotspot-join dialog. Candidates race in parallel
    // with a short cap instead of each eating a full timeout in
    // sequence, which was most of the "slow to start" wait.
    if (await _raceCandidates(
      qr,
      candidates,
      fetchCatalog,
      cap: const Duration(seconds: 3),
    )) {
      return;
    }
    if (qr.hasHotspot && Hotspot.supported) {
      status(
        tr(
          'Joining the receiver hotspot. Android itself may show one system dialog to join it; that is the only approval in the whole flow.',
          'جارٍ الاتصال بنقطة اتصال المستقبِل. أندرويد نفسه ممكن يظهر نافذة نظام واحدة للاتصال فيها، وهاي الموافقة الوحيدة بكل العملية.',
        ),
      );
      _joinedHotspot = await Hotspot.connect(
        HotspotInfo(qr.hotspotSsid!, qr.hotspotPassphrase),
      );
      if (_joinedHotspot) {
        final link = await Hotspot.linkSummary();
        if (link != null) {
          status(
            tr(
              'Hotspot joined ($link). Starting…',
              'اتصلت بنقطة الاتصال ($link). جارٍ البدء…',
            ),
          );
        }
      }
      if (_joinedHotspot &&
          await _raceCandidates(
            qr,
            candidates,
            fetchCatalog,
            cap: const Duration(seconds: 6),
          )) {
        return;
      }
      status(
        tr(
          'Could not join the hotspot automatically. Trying the current network…',
          'ما قدرت أوصل لنقطة الاتصال تلقائياً. عم أجرّب الشبكة الحالية…',
        ),
      );
    }
    if (await _raceCandidates(
      qr,
      candidates,
      fetchCatalog,
      cap: const Duration(seconds: 6),
    )) {
      return;
    }
    throw const SocketException('Receiver is unreachable');
  }

  /// Pairs against every candidate address at once; first success
  /// wins and losers are closed. False when none answered in [cap].
  Future<bool> _raceCandidates(
    PairingQr qr,
    Set<String> candidates,
    bool fetchCatalog, {
    required Duration cap,
  }) async {
    if (candidates.isEmpty || busy) return false;
    busy = true;
    notifyListeners();
    final winner = Completer<bool>();
    var remaining = candidates.length;
    Object? failure;
    for (final address in candidates) {
      () async {
        final next = AirLinkClient(
          qr.peer(address),
          nativeSend: nativeSendHook,
        );
        try {
          final name = await next.pairQr(qr.secret).timeout(cap);
          final catalog = fetchCatalog ? await next.files() : remoteFiles;
          if (winner.isCompleted) {
            next.close();
            return;
          }
          client?.close();
          client = next;
          peerName = deviceDisplayName(name, address);
          remoteFiles = catalog;
          unawaited(AppServices.instance.event('pairing_completed'));
          status(tr('Connected to $name', 'متصل بـ $name'));
          winner.complete(true);
        } catch (e) {
          next.close();
          failure ??= e;
          if (--remaining == 0 && !winner.isCompleted) {
            winner.complete(false);
          }
        }
      }();
    }
    final ok = await winner.future;
    busy = false;
    notifyListeners();
    if (!ok &&
        failure != null &&
        failure is! SocketException &&
        failure is! TimeoutException) {
      // A reachable receiver that refused (stale QR) must say so at
      // once, not hide behind a generic unreachable after retries.
      throw failure!;
    }
    return ok;
  }

  Future<void> addMediaFiles(List<(File, String)> files) async {
    if (busy) return;
    busy = true;
    notifyListeners();
    try {
      await host();
      if (server == null) return;
      await _shareAll(files);
      tab = 1;
      status(
        tr(
          '${selected.length} files ready to send.',
          '${selected.length} ملفات جاهزة للإرسال.',
        ),
      );
    } catch (e) {
      status(describeError(e));
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  List<nsd.Service> get peers =>
      discovery?.services
          .where(
            (s) =>
                s.port != server?.port ||
                !(s.addresses?.any((a) => addresses.contains(a.address)) ??
                    false),
          )
          .toList() ??
      [];
  Future<void> initialize() async {
    try {
      final support = await getApplicationSupportDirectory();
      _settingsFile = File(p.join(support.path, 'settings.json'));
      try {
        settings = AirLinkSettings.fromJson(
          jsonDecode(await _settingsFile!.readAsString()),
        );
      } catch (_) {
        settings = const AirLinkSettings();
      }
      final documents = await getApplicationDocumentsDirectory();
      final root = Directory(p.join(documents.path, 'AirLink Received'));
      store = TransferStore(
        root,
        quota: settings.receiveQuotaBytes,
        freeSpace: () async {
          if (Platform.isMacOS) return null;
          try {
            final mb = await DiskSpace.getFreeDiskSpaceForPath(root.path);
            return mb == null ? null : (mb * 1048576).floor();
          } catch (_) {
            return null;
          }
        },
      );
      await store!.initialize();
      // Application-private, next to settings and history. Loading drops
      // expired or invalid queues and quarantines a corrupt file; partial
      // chunks in the transfer store are never touched by it.
      _resumeStore = ResumeQueueStore(
        File(p.join(support.path, 'resume_queues.json')),
      );
      try {
        resumeQueues = await _resumeStore!.load();
      } catch (_) {
        resumeQueues = [];
      }
      _historyFile = File(p.join(support.path, 'history.json'));
      try {
        history.addAll(
          TransferHistoryEntry.parseList(
            jsonDecode(await _historyFile!.readAsString()),
          ),
        );
      } catch (_) {}
      await refreshReceivedFiles();
      ready = true;
      notifyListeners();
      await host();
    } catch (e) {
      status(describeError(e));
    }
  }

  String get _transferChannelName =>
      tr('AirLink transfers', 'عمليات نقل AirLink');

  /// Display name and whole percentage only: never a path, and no invented
  /// percentage when the total is unknown.
  String _noticeText(String name, int done, int total) {
    final leaf = name.split('/').last;
    if (total <= 0) return leaf;
    final percent = (done.clamp(0, total) * 100 / total).floor();
    return leaf.isEmpty ? '$percent%' : '$leaf · $percent%';
  }

  TransferNotice _outgoingNotice({
    required bool sending,
    required String name,
    required int done,
    required int total,
  }) => TransferNotice(
    id: 'outgoing',
    title: sending
        ? tr('Sending files', 'جارٍ إرسال الملفات')
        : tr('Receiving files', 'جارٍ استقبال الملفات'),
    text: _noticeText(name, done, total),
    done: done,
    total: total,
    actionLabel: tr('Pause', 'إيقاف مؤقت'),
    channelName: _transferChannelName,
  );

  /// Mirrors the incoming queue into the Android notification. A queue the
  /// sender did not announce in full stays indeterminate, exactly as the
  /// Activity screen refuses to guess an overall percentage. Starting may
  /// be refused when the app is in the background; the transfer is unaffected
  /// and no permission dialog is ever sprung on the receiver.
  void _incomingForeground(IncomingTransfer value) {
    switch (value.status) {
      case IncomingBatchStatus.complete:
      case IncomingBatchStatus.cancelled:
        unawaited(foreground.end('incoming'));
      case IncomingBatchStatus.receiving:
      case IncomingBatchStatus.paused:
        final paused = value.status == IncomingBatchStatus.paused;
        final current = value.files
            .where(
              (f) =>
                  f.status == IncomingFileStatus.receiving ||
                  f.status == IncomingFileStatus.verifying,
            )
            .firstOrNull;
        final name = current?.offer.name.split('/').last ?? '';
        unawaited(
          foreground.show(
            TransferNotice(
              id: 'incoming',
              title: paused
                  ? tr('Receiving paused', 'الاستقبال متوقف مؤقتًا')
                  : tr('Receiving files', 'جارٍ استقبال الملفات'),
              text: value.knownQueue
                  ? _noticeText(name, value.done, value.total)
                  : [
                      name,
                      '${value.completed}/${value.files.length}',
                    ].where((part) => part.isNotEmpty).join(' · '),
              done: value.knownQueue ? value.done : 0,
              total: value.knownQueue ? value.total : 0,
              actionLabel: tr('Cancel', 'إلغاء'),
              channelName: _transferChannelName,
            ),
            onAction: cancelIncoming,
          ),
        );
    }
  }

  Future<void> host() async {
    if (server != null || starting || !ready) return;
    starting = true;
    status(tr('Preparing secure connection…', 'جارٍ تجهيز الاتصال الآمن…'));
    try {
      final support = await getApplicationSupportDirectory();
      final identity = await Identity.load(
        Directory(p.join(support.path, 'identity')),
      );
      final next = AirLinkServer(
        identity: identity,
        store: store!,
        name: deviceDisplayName(Platform.localHostname),
        browserPage: await rootBundle.loadString('assets/gateway.html'),
        approvePair: (ip) => approvePair(ip),
        nativeRegister: NativeTransfer.registerOffer,
        nativeSync: NativeTransfer.landedRanges,
        nativeBytes: NativeTransfer.receivedBytes,
        onReceived: (file) {
          status(
            tr(
              'Received and SHA-256 verified.',
              'تم الاستقبال والتحقق بواسطة SHA-256.',
            ),
          );
          unawaited(
            record(
              file.uri.pathSegments.last,
              'received',
              file.path,
              size: _fileSize(file),
              peer: incoming?.sender,
            ),
          );
        },
        onIncoming: (value) {
          final previous = incoming;
          incoming = value;
          _persistIncomingSoon(value);
          _incomingForeground(value);
          if (!busy &&
              (previous == null ||
                  (previous.status == IncomingBatchStatus.complete ||
                          previous.status == IncomingBatchStatus.cancelled) &&
                      value.status == IncomingBatchStatus.receiving)) {
            tab = 3;
          }
          if (value.status == IncomingBatchStatus.receiving) {
            _incomingRefresh ??= Timer.periodic(
              const Duration(milliseconds: 500),
              (_) {
                if (incoming == null ||
                    incoming!.status != IncomingBatchStatus.receiving) {
                  _incomingRefresh?.cancel();
                  _incomingRefresh = null;
                } else {
                  notifyListeners();
                }
              },
            );
          } else {
            _incomingRefresh?.cancel();
            _incomingRefresh = null;
          }
          if (previous == null ||
              previous.status != value.status ||
              previous.completed != value.completed ||
              previous.files.length != value.files.length) {
            notifyListeners();
          }
          if (value.status == IncomingBatchStatus.complete ||
              value.status == IncomingBatchStatus.cancelled) {
            unawaited(_stopHotspotIfIdle());
          }
        },
      );
      try {
        await next.start();
      } on SocketException {
        await next.start(port: 0);
      }
      server = next;
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      addresses = interfaces
          .expand((i) => i.addresses)
          .where((a) => !a.isLoopback && PairingQr.isLocalAddress(a.address))
          .map((a) => a.address)
          .toList();
      if (addresses.isEmpty) addresses = ['127.0.0.1'];
      status(
        tr(
          'Ready. Keep AirLink open during transfer.',
          'جاهز. أبقِ AirLink مفتوحًا أثناء النقل.',
        ),
      );
      try {
        registration = await nsd.register(
          nsd.Service(
            name: 'AirLink-${randomToken(4)}',
            type: '_airlink._tcp',
            port: next.port,
          ),
        );
      } catch (_) {
        status(
          tr(
            'Ready. Discovery unavailable; use the link or QR.',
            'جاهز. الاكتشاف غير متاح؛ استخدم الرابط أو QR.',
          ),
        );
      }
      unawaited(discover());
    } catch (e) {
      status(describeError(e));
    } finally {
      starting = false;
      notifyListeners();
    }
  }

  Future<void> discover() async {
    try {
      if (discovery != null) await nsd.stopDiscovery(discovery!);
      discovery = await nsd.startDiscovery(
        '_airlink._tcp',
        ipLookupType: nsd.IpLookupType.v4,
      );
      discovery!.addListener(notifyListeners);
    } catch (_) {
      status(
        tr(
          'Use a full secure link when discovery is unavailable.',
          'استخدم الرابط الآمن الكامل عند تعذر الاكتشاف.',
        ),
      );
    }
    notifyListeners();
  }

  Future<void> pick({
    bool folder = false,
    FileType type = FileType.any,
    List<(String, String)>? pathsOverride,
  }) async {
    if (busy) return;
    busy = true;
    notifyListeners();
    try {
      await host();
      if (server == null) return;
      final paths = <(File, String)>[];
      if (pathsOverride != null) {
        for (final (path, name) in pathsOverride) {
          paths.add((File(path), name));
        }
      } else if (folder) {
        final directoryUri = await FilePicker.pickDirectory();
        if (directoryUri == null) return;
        if (directoryUri.scheme != 'file') {
          throw const FormatException(
            'This provider does not expose folders as files. Select individual files instead.',
          );
        }
        final directory = directoryUri.toFilePath();
        await for (final entry in Directory(
          directory,
        ).list(recursive: true, followLinks: false)) {
          if (entry is File) {
            paths.add((
              entry,
              p
                  .join(
                    p.basename(directory),
                    p.relative(entry.path, from: directory),
                  )
                  .replaceAll('\\', '/'),
            ));
            if (paths.length > 10000) {
              throw const FormatException(
                'Select a folder with fewer than 10,000 files.',
              );
            }
          }
        }
      } else {
        final result = await FilePicker.pickFiles(type: type);
        for (final f in result) {
          if (f.path != null) paths.add((File(f.path!), f.name));
        }
      }
      await _shareAll(paths);
      tab = 1;
      status(
        tr(
          '${selected.length} files ready to send.',
          '${selected.length} ملفات جاهزة للإرسال.',
        ),
      );
    } catch (e) {
      status(describeError(e));
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> connect(
    String link,
    String code, {
    String? qrToken,
    bool fetchCatalog = true,
  }) async {
    if (busy) return;
    busy = true;
    notifyListeners();
    AirLinkClient? next;
    try {
      next = AirLinkClient(PeerLink.parse(link), nativeSend: nativeSendHook);
      status(
        qrToken == null
            ? tr(
                'Approve on the other device…',
                'وافق على الطلب على الجهاز الآخر…',
              )
            : tr('Connecting and starting…', 'جارٍ الاتصال والبدء…'),
      );
      final name = qrToken == null
          ? await next.pair(code)
          : await next.pairQr(qrToken);
      final catalog = fetchCatalog ? await next.files() : remoteFiles;
      client?.close();
      client = next;
      next = null;
      peerName = deviceDisplayName(name, next!.link.uri.host);
      unawaited(AppServices.instance.event('pairing_completed'));
      remoteFiles = catalog;
      status(tr('Connected to $peerName', 'متصل بـ $peerName'));
    } catch (e) {
      next?.close();
      status(describeError(e));
      rethrow;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> refreshFiles() async {
    try {
      remoteFiles = await client!.files();
      notifyListeners();
    } catch (e) {
      status(describeError(e));
    }
  }

  Future<void> transfer({FileOffer? download}) =>
      _transfer(downloads: download == null ? null : [download]);

  /// [resumed] is a queue read back from disk; [uploads] and [downloads]
  /// are then only its still-available files, and [unavailable] counts the
  /// pending files that had to stay pending. Without [resumed], the queue
  /// is stored before the first byte moves and each verified file is marked
  /// before the next one starts, so a kill at any point leaves an accurate
  /// record. A pause, a lost connection or any other failure leaves the
  /// queue stored; finishing it removes it.
  Future<void> _transfer({
    List<FileOffer>? downloads,
    List<SharedFile>? uploads,
    ResumeQueue? resumed,
    int unavailable = 0,
  }) async {
    if (client == null || busy || store == null) return;
    final queueFiles = uploads ?? selected.toList();
    busy = true;
    unawaited(
      AppServices.instance.event('transfer_started', {
        'direction': downloads == null ? 'upload' : 'download',
        'file_count': downloads?.length ?? queueFiles.length,
        'byte_bucket': AppServices.sizeBucket(
          downloads?.fold<int>(0, (n, f) => n + f.size) ??
              queueFiles.fold<int>(0, (n, f) => n + f.offer.size),
        ),
      }),
    );
    progress = null;
    tab = 3;
    notifyListeners();
    final activeClient = client!;
    // Notification progress is for the whole queue, while the engine reports
    // one file at a time; finished files accumulate in queueDone. Resumed
    // chunks are already inside each file's first report.
    final sending = downloads == null;
    // Resumed queues pass only their still-available pending files, so the
    // foreground notification covers resumed transfers with honest totals.
    final queueTotal = downloads != null
        ? downloads.fold<int>(0, (n, f) => n + f.size)
        : queueFiles.fold<int>(0, (n, f) => n + f.offer.size);
    var completedBytes = 0;
    var failedFiles = 0;
    var completedOk = false;
    fileProgress.clear();
    try {
      // The person just started this on screen, which is both the lawful
      // moment to start a foreground service and the only moment Android
      // 13+ is asked about notifications. A refusal changes nothing here.
      // Never ask for notification permission in the send path and
      // never wait on the foreground service: the first byte moves
      // now, the notification catches up beside it.
      unawaited(
        foreground.show(
          _outgoingNotice(
            sending: sending,
            name: downloads?.firstOrNull?.name ?? '',
            done: 0,
            total: queueTotal,
          ),
          onAction: pause,
        ),
      );
      unawaited(WakelockPlus.enable().catchError((_) {}));
      // Several files move at once under one global chunk budget in
      // the client; progress is per file in [fileProgress] and the
      // aggregate bar/notification sums them honestly.
      var lastReportUi = DateTime.fromMillisecondsSinceEpoch(0);
      void report(String offerId, TransferProgress value) {
        fileProgress[offerId] = value;
        final activeDone = fileProgress.values.fold<int>(
          0,
          (sum, f) => sum + f.done,
        );
        final speed = fileProgress.values.fold<double>(
          0,
          (sum, f) => sum + f.bytesPerSecond,
        );
        final workers = fileProgress.values.fold<int>(
          0,
          (sum, f) => sum + f.workers,
        );
        final done = completedBytes + activeDone;
        progress = TransferProgress(
          fileProgress.length <= 1
              ? value.name
              : tr(
                  '${fileProgress.length} files at once',
                  '${fileProgress.length} ملفات معاً',
                ),
          done,
          queueTotal,
          speed,
          workers,
        );
        if (value.done == value.total) {
          message = tr('Verifying file…', 'جارٍ التحقق من الملف…');
        }
        // Progress callbacks arrive per segment; rebuilding the UI
        // and reposting the notification on every one steals CPU
        // from the transfer itself. Twice a second is plenty.
        final now = DateTime.now();
        if (value.done != value.total &&
            now.difference(lastReportUi) < const Duration(milliseconds: 500)) {
          return;
        }
        lastReportUi = now;
        unawaited(
          foreground.show(
            _outgoingNotice(
              sending: sending,
              name: value.name,
              done: done,
              total: queueTotal,
            ),
            onAction: pause,
          ),
        );
        notifyListeners();
      }

      void fileFinished(String offerId, int size) {
        fileProgress.remove(offerId);
        completedBytes += size;
      }

      /// Up to three files concurrently; the client's chunk budget
      /// keeps total sockets sane. A pause stops new files starting
      /// and surfaces after in-flight ones settle.
      Future<void> runPool<T>(
        List<T> items,
        Future<void> Function(T item) body,
      ) async {
        var cursor = 0;
        Object? cancelled;
        Future<void> worker() async {
          while (cursor < items.length && cancelled == null) {
            if (activeClient.paused) {
              cancelled = TransferCancelled();
              return;
            }
            final item = items[cursor++];
            try {
              await body(item);
            } on TransferCancelled catch (e) {
              cancelled = e;
              return;
            }
          }
        }

        await Future.wait([
          for (var i = 0; i < 3 && i < items.length; i++) worker(),
        ]);
        if (cancelled != null) throw cancelled!;
      }

      activeClient.paused = false;
      if (downloads != null) {
        final queue =
            resumed ?? (await _queueForDownloads(downloads, activeClient));
        final pending = _pendingIds(queue);
        final toDownload = pending == null
            ? downloads
            : downloads.where((o) => pending.contains(o.id)).toList();
        await runPool(toDownload, (offer) async {
          try {
            final file = await activeClient.download(
              offer,
              store!,
              onProgress: (value) => report(offer.id, value),
            );
            await _markQueueItemComplete(queue?.id, offer.id);
            fileFinished(offer.id, offer.size);
            await record(
              offer.name,
              'received',
              file.path,
              size: offer.size,
              peer: peerName,
            );
          } on TransferCancelled {
            rethrow;
          } catch (e) {
            // One failed file must not abandon the rest of the queue;
            // its saved chunks stay resumable.
            failedFiles++;
            fileProgress.remove(offer.id);
            debugPrint('AirLink: ${offer.name} failed: $e');
          }
        });
      } else {
        final queueFuture = resumed != null
            ? Future<ResumeQueue?>.value(resumed)
            : _queueForUploads(queueFiles, activeClient);
        final queue = await queueFuture;
        final pending = _pendingIds(queue);
        final toSend = pending == null
            ? queueFiles
            : queueFiles.where((f) => pending.contains(f.offer.id)).toList();
        for (var offset = 0; offset < toSend.length; offset += 50) {
          if (activeClient.paused) throw TransferCancelled();
          final batch = toSend.skip(offset).take(50).toList();
          await activeClient.announceUploads(
            batch.map((item) => item.offer).toList(),
            deviceDisplayName(Platform.localHostname),
          );
          await runPool(batch, (item) async {
            // From here the offer id is on the wire; the background
            // hash must not switch it to the content-addressed form.
            item.sending = true;
            try {
              await activeClient.upload(
                item.file,
                item.offer,
                onProgress: (value) => report(item.offer.id, value),
                digestFuture: item.digestFuture,
              );
              await _markQueueItemComplete(queue?.id, item.offer.id);
              fileFinished(item.offer.id, item.offer.size);
              await record(
                item.offer.name,
                'sent',
                item.file.path,
                size: item.offer.size,
                peer: peerName,
              );
            } on TransferCancelled {
              rethrow;
            } catch (e) {
              failedFiles++;
              fileProgress.remove(item.offer.id);
              debugPrint('AirLink: ${item.offer.name} failed: $e');
              status(
                tr(
                  '${item.offer.name} did not finish; continuing with the rest. Retry later to resume it.',
                  '${item.offer.name} لم يكتمل؛ أكمل بقية الملفات. أعد المحاولة لاحقًا لاستئنافه.',
                ),
              );
            }
          });
        }
      }
      status(
        failedFiles > 0
            ? tr(
                '$failedFiles file(s) did not finish. Keep both devices on the same network and retry to resume them.',
                '$failedFiles ملف لم يكتمل. أبقِ الجهازين على نفس الشبكة وأعد المحاولة لاستئنافها.',
              )
            : unavailable > 0
            ? tr(
                'SHA-256 verified. $unavailable unavailable files stay in the resume queue.',
                'تم التحقق بواسطة SHA-256. تبقى $unavailable ملفات غير متاحة في قائمة الاستئناف.',
              )
            : tr(
                'Complete. SHA-256 verified.',
                'اكتمل النقل. تم التحقق بواسطة SHA-256.',
              ),
      );
      completedOk = failedFiles == 0;
    } catch (e) {
      status(describeError(e));
    } finally {
      // Complete, paused, or failed: this session no longer needs the
      // process kept alive. An incoming session, if any, still does.
      await foreground.end('outgoing');
      if (completedOk && _joinedHotspot) {
        // Done: leave the receiver hotspot so this phone returns to
        // its normal network. A failed or paused queue keeps the
        // binding so retry resumes without rejoining.
        _joinedHotspot = false;
        client?.close();
        client = null;
        peerName = '';
        await Hotspot.disconnect();
      }
      try {
        await WakelockPlus.disable();
      } catch (_) {}
      busy = false;
      _syncResumeQueues();
      // History is recorded per verified file; make the received list and
      // queue cards reflect the final state even after a pause or failure.
      await refreshReceivedFiles();
      notifyListeners();
    }
  }

  Set<String>? _pendingIds(ResumeQueue? queue) =>
      queue?.pendingItems.map((item) => item.offer.id).toSet();

  void _syncResumeQueues() => resumeQueues = _resumeStore?.queues ?? [];

  /// Persistence must never block a transfer the user asked for: a queue
  /// that cannot be written is reported in the log and the transfer runs
  /// with the old behaviour, where saved chunks still resume by hand.
  Future<ResumeQueue?> _persistQueue(ResumeQueue queue) async {
    final queues = _resumeStore;
    if (queues == null) return queue;
    try {
      final stored = await queues.upsert(queue);
      _syncResumeQueues();
      return stored;
    } catch (e) {
      debugPrint('AirLink: resume queue not persisted: $e');
      return queue;
    }
  }

  Future<void> _markQueueItemComplete(String? queueId, String offerId) async {
    final queues = _resumeStore;
    if (queues == null || queueId == null) return;
    try {
      await queues.markItemComplete(queueId, offerId);
      _syncResumeQueues();
    } catch (e) {
      debugPrint('AirLink: resume progress not persisted: $e');
    }
  }

  Future<ResumeQueue?> _queueForUploads(
    List<SharedFile> files,
    AirLinkClient active,
  ) async {
    if (files.isEmpty) return null;
    try {
      final existing = _resumeStore?.matching(
        kind: ResumeQueueKind.outgoing,
        offerIds: files.map((f) => f.offer.id),
        peerFingerprint: active.link.fingerprint,
      );
      if (existing != null) return await _persistQueue(existing);
      final items = <ResumeQueueItem>[];
      for (final file in files) {
        DateTime? modified;
        try {
          modified = await file.file.lastModified();
        } catch (_) {}
        items.add(
          ResumeQueueItem(
            offer: file.offer,
            sourcePath: file.file.path,
            sourceModifiedAt: modified,
          ),
        );
      }
      return await _persistQueue(
        ResumeQueue.create(
          kind: ResumeQueueKind.outgoing,
          items: items,
          peerName: peerName.isEmpty ? null : peerName,
          peerFingerprint: active.link.fingerprint,
        ),
      );
    } catch (e) {
      debugPrint('AirLink: resume queue not persisted: $e');
      return null;
    }
  }

  Future<ResumeQueue?> _queueForDownloads(
    List<FileOffer> offers,
    AirLinkClient active,
  ) async {
    if (offers.isEmpty) return null;
    try {
      final existing = _resumeStore?.matching(
        kind: ResumeQueueKind.download,
        offerIds: offers.map((f) => f.id),
        peerFingerprint: active.link.fingerprint,
      );
      if (existing != null) return await _persistQueue(existing);
      return await _persistQueue(
        ResumeQueue.create(
          kind: ResumeQueueKind.download,
          items: [for (final offer in offers) ResumeQueueItem(offer: offer)],
          peerName: peerName.isEmpty ? null : peerName,
          peerFingerprint: active.link.fingerprint,
        ),
      );
    } catch (e) {
      debugPrint('AirLink: resume queue not persisted: $e');
      return null;
    }
  }

  /// Chunk events arrive several times a second and the chunks on disk are
  /// already the record of them, so an incoming queue is rewritten only
  /// when its files or their states actually change.
  void _persistIncomingSoon(IncomingTransfer value) {
    if (value.id.isEmpty || value.files.isEmpty) return;
    final files = value.files
        .map((f) => '${f.offer.id}:${f.status.name}')
        .join(',');
    final signature = '${value.id}|${value.status.name}|$files';
    if (signature == _incomingSignature) return;
    _incomingSignature = signature;
    unawaited(_persistIncoming(value));
  }

  Future<void> _persistIncoming(IncomingTransfer value) async {
    final queues = _resumeStore;
    if (queues == null) return;
    try {
      if (value.status == IncomingBatchStatus.complete) {
        await queues.remove(value.id);
        _syncResumeQueues();
        notifyListeners();
        return;
      }
      // Paused and cancelled queues stay stored on purpose: cancelling
      // revokes the session and keeps the chunks, so the sender re-pairing
      // is exactly how it resumes. Forgetting one is cancelResumeQueue.
      // No sender fingerprint is recorded, because a receiver never
      // authenticates the sender's certificate.
      final items = [
        for (final file in value.files)
          ResumeQueueItem(
            offer: file.offer,
            state: file.status == IncomingFileStatus.complete
                ? ResumeItemState.complete
                : ResumeItemState.pending,
          ),
      ];
      final existing = queues.byId(value.id);
      await _persistQueue(
        existing?.copyWith(items: items) ??
            ResumeQueue.create(
              id: value.id,
              kind: ResumeQueueKind.incoming,
              items: items,
              peerName: value.sender,
            ),
      );
      notifyListeners();
    } catch (e) {
      debugPrint('AirLink: incoming queue not persisted: $e');
    }
  }

  /// Reloads expiry state, for example when the activity screen opens.
  Future<void> refreshResumeQueues() async {
    final queues = _resumeStore;
    if (queues == null) return;
    try {
      resumeQueues = await queues.pruneExpired();
    } catch (_) {
      _syncResumeQueues();
    }
    notifyListeners();
  }

  /// Forgets a stored queue. Partial chunks and received files are kept,
  /// and a transfer already in flight is not interrupted; pause it first
  /// if that is what the user means.
  Future<void> cancelResumeQueue(String queueId) async {
    await _resumeStore?.cancel(queueId);
    _syncResumeQueues();
    notifyListeners();
  }

  /// Whether [resumeQueue] can run right now: this device is paired, to
  /// the peer the queue belongs to, and nothing else is transferring.
  /// Incoming queues are never resumable from here.
  bool canResumeQueue(ResumeQueue queue) =>
      !busy &&
      client != null &&
      queue.kind != ResumeQueueKind.incoming &&
      (queue.peerFingerprint == null ||
          queue.peerFingerprint == client!.link.fingerprint);

  StateError _resumeError(String en, String ar) {
    status(tr(en, ar));
    return StateError(en);
  }

  ResumeQueue _storedQueue(String queueId) {
    for (final queue in resumeQueues) {
      if (queue.id == queueId) return queue;
    }
    throw _resumeError(
      'That resume queue no longer exists.',
      'قائمة الاستئناف هذه لم تعد موجودة.',
    );
  }

  /// Scans in, pairs, then resumes: the whole safe sequence in one call.
  /// The QR is checked against the queue's stored public fingerprint before
  /// connecting, so a queue is never sent to a different receiver, and
  /// pairing itself is the ordinary one, with a fresh secret and the
  /// TLS pin; scanning is the consent, no approval tap. Throws [StateError] with the status
  /// already set when the queue cannot resume.
  Future<void> resumeQueueWithQr(String queueId, String qrPayload) async {
    final queue = _storedQueue(queueId);
    if (queue.kind == ResumeQueueKind.incoming) {
      throw _resumeError(
        'This queue resumes when the sender scans this device again.',
        'تُستأنف هذه القائمة عندما يمسح المرسِل رمز هذا الجهاز مجددًا.',
      );
    }
    final qr = PairingQr.parse(qrPayload, checkExpiry: false);
    if (queue.peerFingerprint != null &&
        queue.peerFingerprint != qr.fingerprint) {
      throw _resumeError(
        'That QR is a different device than this queue was sent to.',
        'هذا الرمز لجهاز مختلف عن الجهاز الذي أُرسلت إليه هذه القائمة.',
      );
    }
    await connectQr(qrPayload);
    await resumeQueue(queueId);
  }

  /// Resumes a stored outgoing or download queue over the pairing that is
  /// already established, so call [connectQr] or [connect] first, or use
  /// [resumeQueueWithQr]. Files already marked complete are skipped and
  /// saved chunks are reused by the ordinary protocol.
  ///
  /// Outgoing sources are checked before anything is sent: a missing file,
  /// a changed size, or a changed modification time whose SHA-256 no longer
  /// matches stays pending and is reported, rather than sending different
  /// bytes under the stored digest. A download whose file the peer no
  /// longer shares stays pending too. Throws [StateError], with the status
  /// already set, when nothing can move.
  Future<void> resumeQueue(String queueId) async {
    final queue = _storedQueue(queueId);
    if (queue.kind == ResumeQueueKind.incoming) {
      throw _resumeError(
        'This queue resumes when the sender scans this device again.',
        'تُستأنف هذه القائمة عندما يمسح المرسِل رمز هذا الجهاز مجددًا.',
      );
    }
    final active = client;
    if (active == null) {
      throw _resumeError(
        'Scan the receiver QR again to resume. Nothing was stored that could reconnect by itself.',
        'امسح رمز المستقبِل مجددًا للاستئناف. لم يُحفظ أي شيء يمكنه إعادة الاتصال وحده.',
      );
    }
    if (busy) {
      throw _resumeError(
        'Another transfer is already running.',
        'هناك عملية نقل أخرى جارية بالفعل.',
      );
    }
    if (queue.peerFingerprint != null &&
        queue.peerFingerprint != active.link.fingerprint) {
      throw _resumeError(
        'This queue belongs to a different device than the one connected.',
        'هذه القائمة تخص جهازًا مختلفًا عن الجهاز المتصل.',
      );
    }
    if (queue.kind == ResumeQueueKind.download) {
      try {
        remoteFiles = await active.files();
      } catch (e) {
        status(describeError(e));
        rethrow;
      }
      final shared = remoteFiles.map((f) => f.id).toSet();
      final available = [
        for (final item in queue.pendingItems)
          if (shared.contains(item.offer.id)) item.offer,
      ];
      if (available.isEmpty) {
        throw _resumeError(
          'The other device no longer shares these files. Ask it to select them again.',
          'الجهاز الآخر لم يعد يشارك هذه الملفات. اطلب منه تحديدها مجددًا.',
        );
      }
      await _transfer(
        downloads: available,
        resumed: queue,
        unavailable: queue.pendingItems.length - available.length,
      );
      return;
    }
    final available = <SharedFile>[];
    var unavailable = 0;
    busy = true;
    tab = 3;
    status(
      tr('Checking the files to resume…', 'جارٍ التحقق من ملفات الاستئناف…'),
    );
    try {
      for (final item in queue.pendingItems) {
        final file = File(item.sourcePath!);
        try {
          if (!await file.exists() || await file.length() != item.offer.size) {
            unavailable++;
            continue;
          }
          final stored = item.sourceModifiedAt;
          final modified = await file.lastModified();
          var offer = item.offer;
          if (!offer.digestKnown) {
            // Queued before hashing finished; fill the digest in
            // under the same id the chunks were sent with.
            offer = offer.withDigest(await hashFile(file.path));
          } else if (stored == null ||
              modified.millisecondsSinceEpoch !=
                  stored.millisecondsSinceEpoch) {
            if (await hashFile(file.path) != offer.digest) {
              unavailable++;
              continue;
            }
          }
          available.add(SharedFile(offer, file));
        } catch (_) {
          unavailable++;
        }
      }
    } finally {
      busy = false;
      notifyListeners();
    }
    if (available.isEmpty) {
      throw _resumeError(
        'None of these files is still available unchanged. Select them again.',
        'لا يتوفر أي من هذه الملفات دون تغيير. حدّدها مجددًا.',
      );
    }
    await _transfer(
      uploads: available,
      resumed: queue,
      unavailable: unavailable,
    );
  }

  void pauseIncoming() => server?.pauseIncoming();
  void resumeIncoming() => server?.resumeIncoming();
  void cancelIncoming() => server?.cancelIncoming();
  void dismissIncoming() {
    if (incoming?.status == IncomingBatchStatus.receiving ||
        incoming?.status == IncomingBatchStatus.paused) {
      return;
    }
    incoming = null;
    _incomingRefresh?.cancel();
    _incomingRefresh = null;
    notifyListeners();
  }

  void pause() {
    unawaited(AppServices.instance.event('transfer_paused'));
    client?.paused = true;
    status(
      tr('Pausing after current chunks…', 'جارٍ التوقف بعد الأجزاء الحالية…'),
    );
  }

  static int? _fileSize(File file) {
    try {
      return file.lengthSync();
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveHistory() async {
    try {
      await _historyFile?.writeAsString(
        jsonEncode(history.map((entry) => entry.toJson()).toList()),
      );
    } catch (_) {}
  }

  Future<void> record(
    String name,
    String direction,
    String path, {
    int? size,
    String? peer,
  }) async {
    unawaited(
      AppServices.instance.event('transfer_completed', {
        'direction': direction == 'sent' ? 'upload' : 'download',
        'file_count': 1,
      }),
    );
    history.insert(
      0,
      TransferHistoryEntry(
        name: name,
        direction: direction,
        path: path,
        time: DateTime.now(),
        size: size,
        peer: peer == null || peer.isEmpty ? null : peer,
      ),
    );
    if (history.length > TransferHistoryEntry.maxEntries) {
      history.removeRange(TransferHistoryEntry.maxEntries, history.length);
    }
    await _saveHistory();
    if (direction == 'received') await refreshReceivedFiles();
    notifyListeners();
  }

  /// Forget the local list only; received files stay on disk.
  Future<void> clearHistory() async {
    history.clear();
    await _saveHistory();
    notifyListeners();
  }

  Future<void> refreshReceivedFiles() async {
    final root = store?.root;
    if (root == null) return;
    final found = <ReceivedFile>[];
    try {
      await for (final entry in root.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entry is! File) continue;
        final relative = p.relative(entry.path, from: root.path);
        // Unfinished chunks live here; they are not received files.
        if (p.split(relative).firstOrNull == '.airlink-partials') continue;
        try {
          final stat = await entry.stat();
          found.add(
            ReceivedFile(
              path: entry.path,
              relativePath: relative.replaceAll('\\', '/'),
              size: stat.size,
              modified: stat.modified,
            ),
          );
        } catch (_) {}
      }
    } catch (_) {
      return;
    }
    found.sort((a, b) => b.modified.compareTo(a.modified));
    receivedFiles = found;
    notifyListeners();
  }

  Future<void> disconnect() async {
    client?.close();
    client = null;
    if (_joinedHotspot) {
      _joinedHotspot = false;
      await Hotspot.disconnect();
    }
    if (hotspotInfo != null) {
      hotspotInfo = null;
      await Hotspot.stop();
    }
    remoteFiles = [];
    peerName = '';
    await server?.close();
    server = null;
    incoming = null;
    _incomingRefresh?.cancel();
    if (registration != null) {
      await nsd.unregister(registration!);
      registration = null;
    }
    selected.clear();
    await foreground.endAll();
    status(
      tr('Disconnected. Sessions revoked.', 'تم قطع الاتصال وإلغاء الجلسات.'),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(foreground.endAll());
    _incomingRefresh?.cancel();
    client?.close();
    unawaited(Hotspot.disconnect());
    unawaited(Hotspot.stop());
    unawaited(server?.close() ?? Future<void>.value());
    if (discovery != null) unawaited(nsd.stopDiscovery(discovery!));
    if (registration != null) unawaited(nsd.unregister(registration!));
    super.dispose();
  }
}
