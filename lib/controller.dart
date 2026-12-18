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
import 'local_data.dart';
import 'transfer_foreground.dart';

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
  /// after a fresh pairing with receiver approval, and an incoming queue
  /// only when its sender re-pairs and re-announces it. See [resumeQueue],
  /// [resumeQueueWithQr] and [cancelResumeQueue].
  List<ResumeQueue> resumeQueues = [];

  /// Temporary receive allowance in bytes, as chosen by the user. It counts
  /// unfinished payload twice, because verification briefly needs a second
  /// copy. Offer `receiveQuotaChoicesBytes` and call
  /// [setReceiveQuotaBytes]; real free space is still checked separately.
  int get receiveQuotaBytes => settings.receiveQuotaBytes;

  bool busy = false, starting = false, ready = false;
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
      return tr(
        'Connection interrupted. Keep both devices on the same network and retry to resume.',
        'انقطع الاتصال. أبقِ الجهازين على نفس الشبكة وأعد المحاولة للاستئناف.',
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
    if (value == 2 && server != null) {
      unawaited(refreshQr(rotate: false));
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
        ).encode();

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
      }
      if (rotate || DateTime.now().isAfter(receiver.codeExpires)) {
        receiver.rotateCode();
      }
      notifyListeners();
    } catch (e) {
      status(describeError(e));
    }
  }

  /// Hashes/prepares picked files three at a time instead of one after
  /// another, so a queue of large files stops feeling like a hang before
  /// the transfer can even start.
  Future<void> _shareAll(List<(File, String)> files) async {
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < files.length) {
        final (file, name) = files[cursor++];
        status(tr('Preparing $name…', 'جارٍ تجهيز $name…'));
        final item = await server!.share(file, relativeName: name);
        selected.removeWhere((f) => f.offer.id == item.offer.id);
        selected.add(item);
        notifyListeners();
      }
    }

    await Future.wait([
      for (var i = 0; i < 3 && i < files.length; i++) worker(),
    ]);
  }

  Future<void> connectQr(String payload) async {
    final qr = PairingQr.parse(payload, checkExpiry: false);
    Object? failure;
    for (final address in qr.addresses) {
      try {
        await connect(qr.peer(address).full, '', qrToken: qr.secret);
        return;
      } on SocketException catch (e) {
        failure = e;
      } on TimeoutException catch (e) {
        failure = e;
      }
    }
    throw failure ?? const SocketException('Receiver is unreachable');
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
        name: Platform.localHostname,
        browserPage: await rootBundle.loadString('assets/gateway.html'),
        approvePair: (ip) => approvePair(ip),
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
              const Duration(milliseconds: 250),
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
      await discover();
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

  Future<void> connect(String link, String code, {String? qrToken}) async {
    if (busy) return;
    busy = true;
    notifyListeners();
    AirLinkClient? next;
    try {
      next = AirLinkClient(PeerLink.parse(link));
      status(
        tr('Approve on the other device…', 'وافق على الطلب على الجهاز الآخر…'),
      );
      final name = qrToken == null
          ? await next.pair(code)
          : await next.pairQr(qrToken);
      final catalog = await next.files();
      client?.close();
      client = next;
      next = null;
      peerName = name;
      unawaited(AppServices.instance.event('pairing_completed'));
      remoteFiles = catalog;
      status(tr('Connected to $name', 'متصل بـ $name'));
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
    var queueDone = 0;
    try {
      // The person just started this on screen, which is both the lawful
      // moment to start a foreground service and the only moment Android
      // 13+ is asked about notifications. A refusal changes nothing here.
      await foreground.show(
        _outgoingNotice(
          sending: sending,
          name: downloads?.firstOrNull?.name ?? '',
          done: 0,
          total: queueTotal,
        ),
        onAction: pause,
        requestNotificationPermission: true,
      );
      try {
        await WakelockPlus.enable();
      } catch (_) {}
      void report(TransferProgress value) {
        progress = value;
        if (value.done == value.total) {
          message = tr('Verifying file…', 'جارٍ التحقق من الملف…');
        }
        unawaited(
          foreground.show(
            _outgoingNotice(
              sending: sending,
              name: value.name,
              done: queueDone + value.done,
              total: queueTotal,
            ),
            onAction: pause,
          ),
        );
        notifyListeners();
      }

      activeClient.paused = false;
      if (downloads != null) {
        final queue =
            resumed ?? (await _queueForDownloads(downloads, activeClient));
        final pending = _pendingIds(queue);
        for (final offer in downloads) {
          if (pending != null && !pending.contains(offer.id)) continue;
          if (activeClient.paused) throw TransferCancelled();
          final file = await activeClient.download(
            offer,
            store!,
            onProgress: report,
          );
          await _markQueueItemComplete(queue?.id, offer.id);
          queueDone += offer.size;
          await record(
            offer.name,
            'received',
            file.path,
            size: offer.size,
            peer: peerName,
          );
        }
      } else {
        final queue =
            resumed ?? (await _queueForUploads(queueFiles, activeClient));
        final pending = _pendingIds(queue);
        final toSend = pending == null
            ? queueFiles
            : queueFiles.where((f) => pending.contains(f.offer.id)).toList();
        for (var offset = 0; offset < toSend.length; offset += 50) {
          if (activeClient.paused) throw TransferCancelled();
          final batch = toSend.skip(offset).take(50).toList();
          await activeClient.announceUploads(
            batch.map((item) => item.offer).toList(),
            Platform.localHostname,
          );
          for (final item in batch) {
            if (activeClient.paused) throw TransferCancelled();
            await activeClient.upload(
              item.file,
              item.offer,
              onProgress: report,
            );
            await _markQueueItemComplete(queue?.id, item.offer.id);
            queueDone += item.offer.size;
            await record(
              item.offer.name,
              'sent',
              item.file.path,
              size: item.offer.size,
              peer: peerName,
            );
          }
        }
      }
      status(
        unavailable > 0
            ? tr(
                'SHA-256 verified. $unavailable unavailable files stay in the resume queue.',
                'تم التحقق بواسطة SHA-256. تبقى $unavailable ملفات غير متاحة في قائمة الاستئناف.',
              )
            : tr(
                'Complete. SHA-256 verified.',
                'اكتمل النقل. تم التحقق بواسطة SHA-256.',
              ),
      );
    } catch (e) {
      status(describeError(e));
    } finally {
      // Complete, paused, or failed: this session no longer needs the
      // process kept alive. An incoming session, if any, still does.
      await foreground.end('outgoing');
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
  /// pairing itself is the ordinary one, with a fresh secret, approval on
  /// the receiver and the TLS pin. Throws [StateError] with the status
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
          if (stored == null ||
              modified.millisecondsSinceEpoch !=
                  stored.millisecondsSinceEpoch) {
            if (await hashFile(file.path) != item.offer.digest) {
              unavailable++;
              continue;
            }
          }
          available.add(SharedFile(item.offer, file));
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
    unawaited(server?.close() ?? Future<void>.value());
    if (discovery != null) unawaited(nsd.stopDiscovery(discovery!));
    if (registration != null) unawaited(nsd.unregister(registration!));
    super.dispose();
  }
}
