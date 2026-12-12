# AirLink

Flutter/Dart local file transfer application with a black/neon-green interface, paper-plane mark, English by default, and an explicit **العربية** button at the top. Arabic switches the entire layout to RTL. A language explicitly chosen by the user is remembered. File transfers stay on the local network without accounts, a VIP tier or a cloud relay. Android 1.2 adds a home-page AdMob banner and optional Firebase usage/error reporting and update announcements; these optional services need internet.

Project page draft: [PROJECT.md](PROJECT.md). Firebase/AdMob status and the owner console/device checklist: [FIREBASE-ADMOB.md](FIREBASE-ADMOB.md). Before any public release: [RELEASE.md](RELEASE.md).

## Use

1. Open AirLink on devices connected to the same Wi-Fi or a hotspot. Keep the apps open.
2. On the **receiver**, open **Receive** to display its QR. On the **sender**, choose Photos, Videos, Music or Files, then tap **Scan receiver QR & send**. Approve on the receiver. The scanned QR supplies the local addresses, expiring 256-bit pairing secret and exact TLS certificate pin. No manual link or numeric code is required.
3. Android photo/video/music libraries use real albums and small thumbnails. Select all includes media beyond the loaded page; Deselect all affects the current album only. iOS uses photo/video albums and the file picker for music. The Apps button opens application selection directly; installed Android apps show their original icons, loaded on demand with a bounded cache. Readable single-APK applications are supported, and an application Android installed in several parts is sent as one folder containing base.apk, every installed split under its original name, and INSTALL.txt. A split set is not a single tappable APK: it needs a split-APK installer or `adb install-multiple`, and the sender's ABI, density, and language splits may not match another device. See ANDROID-TRANSFER.md. The Files picker retains categories, search and import; Select all applies to its current filter.
4. For devices without AirLink, expand Browser compatibility. Open the address in a browser, compare the TLS certificate fingerprint, enter the browser code and approve on the host. This optional browser path supports uploads and downloads and is separate from app-to-app QR pairing.
5. Unfinished native queues are remembered across an app kill or restart as local metadata only, without QR secrets or session credentials. They never auto-resume: in Activity, scan a fresh receiver QR, get receiver approval again, and verified saved chunks are reused. Changed or missing source files stay pending. Short connection failures retry automatically. On Android a foreground transfer service with a progress notification keeps a running transfer alive while AirLink is in the background or the screen is off, within the platform limits in ANDROID-TRANSFER.md. This flow is automated-test verified, not yet hardware-tested on two devices.

Received files are saved under **AirLink Received** in the application's documents directory. Activity lists finished received files with open/share actions where the platform supports them, plus a local transfer history; Settings shows the exact path. On iOS the documents directory is exposed to Files through file sharing.

## Receiving progress

When another AirLink sends files, the receiver opens Activity with the incoming queue. It displays committed bytes, a verified/receiving/waiting state for each file, current transfer speed and estimated remaining time. Updated native senders announce queues in groups of up to 50; older clients and browser uploads show only files already announced, so no guessed overall percentage is displayed. Only verified files are marked completed. Receiver pause rejects new requests while in-flight chunks may finish; updated native senders wait and retry automatically, whereas older senders/browser may need to retry after Resume. Cancel revokes the sender's session, retains already verified files and saved chunks, and requires re-pairing to resume. A native receiver accepts one active incoming queue at a time.

## Implementation

- TLS native server; native clients pin the certificate SHA-256 obtained from the receiver QR before sending pairing credentials. Discovery alone does not establish trust. The bounded/versioned QR parser rejects hostnames and public internet addresses. During live pairing, QR expiry is enforced by the receiver using its own clock, allowing devices with different wall clocks to connect. The parser's standalone expiry validation remains enabled by default.
- Cryptographically random 256-bit QR secrets and optional six-digit browser codes expire after 10 minutes; Refresh QR rotates both; host approval expires after 40 seconds; 5 attempts per source/minute; at most 16 authenticated 12-hour sessions. Disconnect revokes sessions.
- 2 MiB atomic disk chunks, persisted manifests, bounded streaming, retry/backoff, adaptive 1–4 connections, range downloads, SHA-256 validation before publication, same-content deduplication, serialized collision-safe finalization, and folder-relative paths with traversal/reserved-name checks.
- Hashing/key generation run in Dart isolates. Browser hashing runs in a worker with incremental SHA-256; it never reads a whole file into memory. UI updates are limited to periodic progress/chunk events. File lists use pages of 50 entries.
- Disk free-space preflight on Android/iOS/Windows/Linux where the plugin supplies it; macOS relies on the receive allowance and actual I/O errors. The default temporary receive allowance is 20 GiB, including a second copy during final verification (approximately 10 GiB maximum unfinished payload). The receive limit is adjustable in Settings and applies to the running store immediately. It is unrelated to payment.
- Browser sessions remain in memory. Browser download URLs use 30-second, one-use tickets rather than session credentials. The gateway is same-origin only, has no external assets, and does not enable permissive CORS.

## Build and verify

Developed using Flutter 3.47.9 / Dart 3.13.7. Commit/use `pubspec.lock` for repeatability. Dependencies were selected from their current published APIs; no universal speed claim is made.

```sh
flutter pub get
flutter analyze
flutter test
cd packages/airlink_core
dart pub get
dart test
dart run bin/benchmark.dart benchmark.json
cd ../..
node tool/gateway_hash_test.cjs
flutter build windows --release
flutter build apk --release
```

Windows builds need Visual Studio C++ tools. If Windows has no symbolic-link privilege, after dependency resolution run `tool/windows_junctions.ps1` and rerun `flutter pub get`. It creates junctions only inside generated plugin directories. It does not change Windows settings.

The default Android release signing currently uses the local debug key for test distribution. Supply a private release keystore before Play publishing; no signing key is included in the source package. iOS/macOS need an Apple development machine and signing identity. Linux needs the Flutter Linux toolchain and desktop plugin prerequisites.

The browser implementation is **assets/gateway.html**, served by a running native host. It is not a separately hosted Flutter Web app. The generated `web/` launcher scaffold is not a supported build target for this native `dart:io` application.

## Compatibility and remaining validation

Configured targets: Android 7/API 24+, iOS 15+, macOS 12+, Windows 10+ (mDNS plugin requires 1903+), and Linux source. These are source/toolchain requirements, not evidence that every device has been tested.

- Windows release was built. Automated UI renders were inspected in English and Arabic; native camera and media permission flows still require hardware testing. Automated Flutter phone/desktop/RTL/large-text checks, core protocol tests and browser hash-worker vectors are included. See the delivered verification report for exact results/artifacts.
- No Android/iOS/macOS/Linux hardware transfer matrix or Wi-Fi throughput/battery/FPS test is claimed. Apple builds cannot be produced on Windows. Android build availability is reported separately.
- Native mDNS is implemented through nsd for Android/iOS/macOS/Windows. Browsers cannot browse mDNS. Guest Wi-Fi/client isolation, VPN interfaces and firewalls can prevent discovery or transfer. QR includes alternative local IPv4 addresses; the sender tries them automatically. IPv6-only LAN hosting is not implemented in the UI.
- The in-app scanner supports Android/iOS/macOS. Android bundles its barcode model for offline first use. Windows/Linux can display the receiver QR and serve files to browsers; camera scanning on those desktop targets is not implemented. Desktop media categories use native filtered file selection rather than a device-wide indexed gallery.
- Folder sending requires the picker to expose readable filesystem paths. Some Android document-tree/content providers cannot do this; choose multiple individual files instead. Empty directories, symbolic links and unrestricted iOS filesystem access are not supported. Split-APK sets include only the splits installed on the sender, are never merged or re-signed, and may not install on a device with a different ABI, density, or language; unreadable or archived apps are not listed. Android media selected inside AirLink may be staged in private cache, requiring additional space; clear the application cache only after transfers have finished.
- Android has a `dataSync` foreground transfer service: the Flutter engine still owns the transfer, and the service only keeps the process alive, holds a partial wake lock, and shows progress with Pause (outgoing) or Cancel (incoming). A start the OS refuses (for example an incoming transfer beginning in the background), the Android 15+ six-hour dataSync budget, OEM battery policy, swiping the app away, or force-stop can still end keep-alive or the transfer; saved chunks resume. Other platforms have no background transfer integration, so both apps should stay in the foreground there; the OS can suspend receiving. Device behaviour is not yet hardware-tested; see ANDROID-TRANSFER.md. No Wi-Fi Direct/hotspot creation is automated.
- Browser uploads are chunked/resumable/verified. Browser downloads use the browser download manager; AirLink-side whole-file verification, parallel range resume and folder hierarchy preservation for browser downloads require the native app.
- Original conversation images and previous Java sources were not returned by the conversation tool or located in the searched project/download folders. This implementation follows the supplied black/neon-green/paper-plane direction. Pixel-exact matching to the original attachments is unverified; the supplied icon is a reconstruction.
- An HTTPS-inspecting antivirus initially replaced local TLS certificates on the development PC. Production pinning correctly refused them. An explicitly opted-in test-only proxy harness exists in `packages/airlink_core/test/support.dart`; it is not used by the application. Later strict tests passed without that opt-in. Never disable certificate checks in production to work around interception.

## العربية

اللغة الافتراضية هي الإنجليزية للجميع، وزر **العربية** ظاهر أعلى الشاشة. عند اختيار العربية يتغير اتجاه الواجهة إلى اليمين لليسار ويصبح الزر **English**. يُحفظ اختيار المستخدم فقط، ولا تُختار العربية تلقائيًا بناءً على لغة الجهاز.

المستقبِل يفتح استقبال ويعرض QR، والمرسِل يحدد الملفات ثم يمسح رمز المستقبِل. لا يلزم لصق رابط أو كتابة رمز بين التطبيقين. يوجد تحديد الكل وإلغاء تحديد الكل داخل قسم الوسائط أو المجلد المفتوح. شغّل الجهازين على نفس الشبكة، ووافق على الطلب في المستقبِل. بعد الانقطاع أعد إرسال نفس الملفات للاستكمال. أبقِ التطبيقين مفتوحين؛ لا توجد VIP أو اشتراكات.

صور الواجهات المرفقة ناتجة عن رسم واجهات Flutter المبرمجة؛ ليست صورًا ملتقطة من هواتف فعلية. اقرأ تقرير التحقق لمعرفة النسخ التي بُنيت فعلًا والقيود المتبقية.

## Version 1.1 UI assets

Application icon widgets are inline SVG paths, independent of icon fonts. The existing paper-plane PNG is packaged in the app header and launchers. The exact original approved attachment is unavailable. Only locally available iOS media is prepared; cloud-only assets are skipped. Media may require private cache space. The rewrite prototype in Rust is not part of this release; the delivered app remains Flutter/Dart by user choice.
