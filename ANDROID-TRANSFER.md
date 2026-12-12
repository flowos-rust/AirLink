# Android transfer service and split APKs

Two Android pieces, one rule: **the Flutter engine owns every transfer.**
Sockets, chunks, resume state, pairing, and SHA-256 verification stay in
Dart (`lib/controller.dart`, `packages/airlink_core`) exactly as on other
platforms. Native code only keeps the process alive with a notification, and
reports which APK files Android installed for an app.

`lib/main.dart` needs no changes for either feature.

## Foreground transfer service

Files: `lib/transfer_foreground.dart` (Dart facade),
`android/.../TransferForegroundService.kt` (service),
`android/.../TransferServiceBridge.kt` (channel + permission),
`android/.../TransferNoticeState.kt` (pure, host-tested state).

### Why `dataSync`

The app targets the current Flutter target SDK (CI builds against
platforms;android-36), so Android 14+ rules apply: every foreground service
declares a type and holds the matching permission. `dataSync` is the type for
user-started uploads/downloads and data transfer, which is exactly this
feature; it has no runtime prerequisite permission. The manifest declares
`FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_DATA_SYNC` (ignored before API 34),
and `android:foregroundServiceType="dataSync"` on a non-exported service.
`WAKE_LOCK` and `POST_NOTIFICATIONS` were already declared.

Not chosen: `specialUse` (needs a justification for something a real type
already covers), `connectedDevice` (for companion/Bluetooth/USB-style device
links, not LAN file transfer), WorkManager/user-initiated data transfer jobs
(the work is a live, user-watched, peer-to-peer session owned by the Flutter
engine, not deferrable or restartable native work).

Known platform limits, handled rather than hidden:

- **Android 12+ background starts.** A foreground service may normally only
  be started while the app is visible. Outgoing transfers and downloads start
  it at the moment the person starts them on screen. An incoming transfer is
  normally preceded by an on-screen approval, but if the app has since been
  backgrounded the start can be refused: the exception is caught, the
  transfer continues without keep-alive, and progress events never retry the
  start. The next new session may.
- **Android 15+ `dataSync` budget.** 6 hours of background `dataSync` time
  per 24 hours (user interaction resets it). `Service.onTimeout` is
  implemented (both overloads): the service stops within the required
  seconds and tells Dart, which stops sending updates. The Dart transfer is
  not cancelled; if the process is later killed, saved chunks resume.
- **Android 13+ notifications.** `POST_NOTIFICATIONS` is requested at most
  once per process, only when the person starts an outgoing transfer or
  download on screen — never sprung on a receiver. Refusal never blocks a
  transfer or the service: Android hides the notification but still lists
  the service in the task manager, and updates go through `startForeground`
  again so that entry stays current. The channel (`airlink_transfers`,
  low importance, no badge) is named in the app's chosen language; if the
  person changes channel settings, Android keeps their choice.
- **Screen off.** A foreground service alone does not keep the CPU running,
  so the service holds a partial wake lock with a 2-hour timeout, refreshed
  by progress at most every 30 minutes, released on destroy. No Wi-Fi lock:
  the low-latency lock only applies to foreground, screen-on use, and
  transfer traffic is unicast.
- **Engine death.** Swiping AirLink away, force-stop, an OEM kill, or a
  reboot ends the transfer, because the engine that owns it is gone. The
  service is `START_NOT_STICKY`, stops in `onTaskRemoved`, and is stopped
  when the activity is destroyed, so it never shows progress nobody is
  making. This version still does not silently restart a queue; sending the
  same files again resumes saved chunks. Battery-saver/OEM policies can
  still restrict networking or kill the process despite a foreground
  service — that is a device limit, not something to promise away.
- **Scope.** The service runs only while bytes are moving (or an incoming
  queue is paused by the person). Idle hosting, discovery, QR display, and
  picking/hashing files before a transfer get no foreground service, which
  is both the honest behaviour and what the `dataSync` type is for.
- **Play policy.** Publishing needs the Play Console foreground-service
  declaration for `dataSync` (feature description and a video of a person
  starting a transfer). The use is user-started and user-visible, which is
  what the type is for.

The notification shows a localized title (Sending/Receiving/Receiving
paused), the current file's display name and whole percentage, and a progress
bar. Unknown totals stay indeterminate — an incoming queue the sender did not
announce in full gets no invented percentage, matching the Activity screen.
No absolute paths or peer addresses are sent to native code, and visibility
is private, so file names stay off the lock screen. Tapping the notification
opens AirLink. The one button is **Pause** for an outgoing transfer/download
(the same resumable pause as the UI) and **Cancel** for an incoming queue
(the same session-revoking cancel as the UI); it reaches the non-exported
service through an immutable `PendingIntent` and is forwarded to Dart, which
acts only if that session is still the one displayed.

### Exact Dart API (`lib/transfer_foreground.dart`)

```dart
final foreground = TransferForeground(); // no-op off Android

// Begin a session, or update it if the id exists. Safe on every progress
// event: updates are throttled to 800 ms, except terminal, title, button,
// and known/unknown-total changes. Returns whether the service is running.
Future<bool> show(
  TransferNotice notice, {
  void Function()? onAction,          // notification button, if displayed
  bool requestNotificationPermission = false, // user-started, on screen only
});

Future<void> end(String id);  // service stops when the last session ends
Future<void> endAll();        // disconnect / dispose
bool has(String id);
bool get active;
bool get serviceRunning;      // diagnostics only
```

`TransferNotice({id, title, text, done = 0, total = 0, actionLabel,
channelName})` — `id` is a stable session key (`outgoing`, `incoming`),
`total == 0` means genuinely unknown, byte counts are clamped, and strings
must already be localized and path-free. Sessions are reference counted: an
outgoing and an incoming transfer can overlap, the notification shows the
earliest active session and switches when it ends, and channel work is
serialized so a fast transfer cannot stop the service before its start was
delivered. Nothing in the facade throws into a transfer.

Already integrated in `lib/controller.dart`, with no UI changes:
`AirLinkController({TransferForeground? foreground})` (injectable for tests);
`transfer()` shows/ends `outgoing` with whole-queue progress (finished files
accumulate, resumed chunks are in the engine's first report) and `pause` as
the button; the server's `onIncoming` shows/ends `incoming` with
`cancelIncoming` as the button; `disconnect()` and `dispose()` call
`endAll()`. A future transfer kind only needs its own session id and the same
three calls.

### Exact platform channel

`app.airlink.airlink/transfer`, registered by `TransferServiceBridge` in
`MainActivity.configureFlutterEngine` (permission request code 993; 991 is
the picker, 992 Firebase updates).

Dart → native, every reply a `bool`, no reply ever gates a transfer:

| Method | Arguments | Reply |
|---|---|---|
| `requestNotificationPermission` | — | granted, or true before API 33 |
| `start` | notice map | service running or start accepted |
| `update` | notice map | a service instance rendered it |
| `stop` | — | true |

Notice map: `{id: String, title: String, text: String, done: int,
total: int, actionLabel: String?, channelName: String?}`. Native caps string
lengths, clamps bytes, and refuses a blank id/title.

Native → Dart: `action` with `{id: String}` (button tapped), `stopped` with
no arguments (time limit, task removed, or a start the OS refused after
accepting the intent).

## Split APKs

Files: `lib/app_bundle.dart` (pure naming + install notes),
`lib/airlink_picker.dart` (expansion and UI), picker channel in
`MainActivity.kt`.

An app Android installed in several parts is transferred as a **set of real
files in one folder**, never merged into a fake single APK and never re-signed:

```
Camera (com.example.camera) (split APK)/
  base.apk
  split_config.arm64_v8a.apk
  split_config.xxhdpi.apk
  split_config.ar.apk
  split_feature_camera.apk
  INSTALL.txt
```

Why a folder and not a `.apks`/zip archive: the installed APKs are hashed and
streamed where they already are, so there is no staging copy, no extra
gigabytes of cache, and no archive step to fail; each part keeps the existing
per-file chunking, resume, deduplication, and SHA-256 verification; and the
receiver can see exactly what arrived. Split-APK installers accept a folder
of APKs, and `adb install-multiple` takes the files directly. The cost is
that history/activity list parts individually, and the set is several files
to keep together — `INSTALL.txt` (English and Arabic) says so.

Rules:

- Native listing reports `label`, `packageName`, `parts` (base + every entry
  of `splitSourceDirs`), and the total size, so the picker shows
  "N parts · split APK" and the real transfer size. If any part is unreadable
  or empty, the paths repeat, or there are more than 128 parts, the app is
  omitted rather than offered as a set that cannot install. A split app is
  never displayed with a single `.apk` name.
- `prepare` returns one row per real file — `{id, path, size}` for media,
  plus `{part: "base"|"split", fileName}` for APK parts — and rechecks that
  every part still exists at the listed size, so an app updated since listing
  asks for a refresh instead of mixing versions. Dart rechecks the part count
  and that exactly one part is the base.
- Naming is pure Dart and host-tested. The folder carries the sanitized label
  and package name (same-label apps cannot merge); splits keep their original
  file names because those names say which ABI/density/language/feature a
  part is for; separators, control and bidi-override characters, reserved
  Windows names, and traversal-looking components are removed; collisions
  (case-insensitive) get suffixes; components fit 255-byte filesystems. The
  transfer core still validates every joined path with `safeRelativePath`.
  Sender absolute paths are never transferred or written into `INSTALL.txt`.
- Single-APK apps keep working, with the label now sanitized the same way
  (a label containing `/` previously produced a broken name).

Install limits, also in `INSTALL.txt` and the picker: there is no single APK
to tap, and `base.apk` alone will fail or be broken; the whole set must go to
a split-APK installer or `adb install-multiple`. The splits are the ones
Android chose for the sender, so ABI, density, and language splits may not
match another device, and feature splits never installed on the sender are
not included (the app may try to download them). Parts must stay from one
version and signature; Android may refuse a different signature or a
downgrade. AirLink cannot grant install permission, and archived or
otherwise unreadable apps simply do not list. An app updated *during* a
transfer can make that transfer fail; pick it again.

## Tests and what still needs a device

- `test/transfer_foreground_test.dart` — facade sessions, throttling,
  permission-once, refused starts, system stops, button routing, clamping.
- `test/app_bundle_test.dart` — set paths against the real
  `safeRelativePath`, hostile labels/names, collisions, Unicode limits,
  install-note contents.
- `android/app/src/test/.../TransferNoticeStateTest.kt` — pure Kotlin channel
  parsing/progress (`./gradlew :app:testDebugUnitTest` where a wrapper/SDK
  exists; CI does not run it yet, and the picker widget itself cannot be
  host-tested for Android because `Platform.isAndroid` gates the channel).

Still device-only, none of it claimed here: notification appearance and
button behaviour on Android 13/14/15/16, permission grant/deny, screen-off
and backgrounded transfer survival per OEM, the 6-hour `dataSync` timeout
(testable with `adb shell am compat enable FGS_INTRODUCE_TIME_LIMITS` and a
shortened `data_sync_fgs_timeout_duration`), incoming start refusal while
backgrounded, swipe-away behaviour, and installing a transferred split set on
same- and different-ABI devices.
