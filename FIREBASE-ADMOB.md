# Android Firebase and AdMob in AirLink 1.2

Firebase Android app `app.airlink.airlink` is configured in project `wameed-87bd4`. The supplied client configuration is in `android/app/google-services.json`, with the unrelated Wameed client entry removed. This is a Firebase client configuration, not an Admin SDK service-account key.

Firebase uses the official Android Analytics, Crashlytics and Messaging SDKs through the existing Kotlin/Flutter platform bridge. Gradle uses Google Services 4.6.0, Crashlytics 3.0.8 and Firebase BoM 35.2.0. This avoids adding a Firebase desktop C++ runtime to the offline desktop application. The Dart UI and transfer engine remain Flutter/Dart.

## User choices

Under Settings → Diagnostics & updates, the user can enable:

- Usage statistics and error reports. This is off until enabled. Events include screen names, transfer direction, file counts and coarse size buckets. No filenames, file content, peer IP addresses, pairing secrets or raw filesystem error messages are analytics fields. Dart errors are reported as non-fatal error types with stack frames; the native Android SDK handles native Java/Kotlin crash reporting. Native Flutter engine C/C++ crash symbolication is not configured.
- Update notifications. This requests notification permission on Android 13+ and subscribes to `airlink_updates`. FCM persists topic operations while offline. Internet and Google Play services are required for delivery. Turning it off unsubscribes and deletes the FCM token. It does not install APK updates automatically.

Do not equate Analytics usage counts with APK downloads. Firebase Analytics in the console must be enabled for this project, and a real event / crash must be received before dashboard reporting can be considered verified.

## Sending an update announcement

1. Install the new Android app, open Settings, and enable Update notifications.
2. In this Firebase project's Messaging console, compose a notification and target topic `airlink_updates`.
3. Send a test announcement and check foreground and background delivery on a connected Android device. This code change does not send an announcement to existing users.

Notification taps open AirLink. No remote message can trigger automatic APK installation or execute a remote download.

## Ads

- Android AdMob App ID: `ca-app-pub-7281323779944158~1986449090`
- Android banner unit: `ca-app-pub-7281323779944158/4860024441`
- A responsive banner is shown only on Home, separated from the navigation controls. No full-screen ads interrupt transfers.
- UMP consent information is refreshed before requests, required forms are displayed on Home, and `canRequestAds()` gates initialization. When required, ad privacy choices remain accessible from Settings. Publish the applicable Privacy & messaging message in the AdMob console for this App ID.
- No ad or Firebase failure prevents local transfers. An offline/unfilled banner is hidden and retries with a bounded delay while Home is mounted.
- Debug builds use Google's test banner. CI release APKs also use test ads. For a release-mode test: `flutter build apk --release --dart-define=AIRLINK_TEST_ADS=true`. An ordinary `flutter build apk --release` uses the supplied real banner ID. Test devices must use test ads; never click your own production ads.

Firebase/AdMob are configured only for Android. No Apple Firebase config or iOS AdMob IDs were supplied. iOS/macOS/Windows/Linux file transfer source remains independent of these Android services.

## Verification limits

Automated tests check diagnostics opt-in, allowed event fields, no raw error-message upload, disabled services on desktop, safe handling of service failures, and consent/offline ad initialization gates. They do not prove that a production ad has filled, that an Analytics event has arrived, that a native crash report has arrived, or that an FCM message has been delivered. Those need an actual device and the service dashboards.

## Audit status: what the repository proves, and what it does not

Android was already linked to Firebase before this audit; no new project,
app registration or configuration file was created, and none is needed for
the code to build. Checked from the repository, without printing any
configuration value:

- `android/app/google-services.json` exists, is committed, contains exactly
  one Android client, and that client's package name matches both the
  `applicationId` and the `namespace` in `android/app/build.gradle.kts`.
  Project information and non-empty client key/app-id fields are present.
  It is a client configuration, not an Admin SDK or service-account key; no
  service-account credential exists in the repository and none must be added.
- The Google Services and Crashlytics Gradle plugins are applied, and
  Analytics, Crashlytics and Messaging come from the Firebase BoM. The
  manifest disables Analytics collection, Crashlytics collection and
  Messaging auto-init by default, so a fresh install collects nothing and
  creates no FCM token until the user opts in.
- Both options are independent and off by default. Turning on update
  notifications does not enable diagnostics, and turning diagnostics off
  denies consent again, stops collection, resets local Analytics data and
  deletes unsent Crashlytics reports. Data already received by Google is not
  recalled by the switch; retention and deletion are console settings.
- Event fields are allowlisted per key on both sides of the Flutter/Kotlin
  channel: a value that is valid for one field is dropped from every other
  field, string fields accept no numbers, and `file_count` is the only
  numeric field and is bounded. Sizes are coarse buckets. Error reports carry
  the Dart error type and stack frames rebuilt from a frame number, a symbol
  and at most a `package:`/`dart:` location, so error messages, `file:` URIs,
  absolute paths, addresses and pairing secrets cannot ride along. The
  Kotlin side re-checks every line.
- Local transfer stays local and account-free: no Firebase Auth, Firestore,
  Storage or cloud relay is used, and no file, filename, peer address or
  pairing secret is sent to Firebase. Desktop and Apple builds make no
  service calls at all.

Two honest caveats about the optional services themselves. When a user opts
in, the Firebase SDKs also handle Google's standard app/device/session
metadata for that service, and Google's servers necessarily see the device's
public internet address, as with any internet request; the allowlist above
limits what AirLink adds, and ad storage/personalization consent stays
denied. And FCM topic subscribe/unsubscribe and token deletion are network
operations: made offline, they take effect when the device reconnects, so a
notification already in flight can still arrive shortly after updates are
turned off.

None of this proves anything about the live console. A repository cannot show
that Analytics is enabled for the project, that an event or crash arrived,
that the topic exists, or that the configuration still matches the console
if the project was changed there. Only the owner checks below can.

## Owner checklist: Firebase console and a real device

1. In the Firebase console for this project, confirm the Android app is the
   one named at the top of this file, and that Google Analytics is enabled
   and linked. If the console configuration was ever re-downloaded or the
   app re-registered, replace `android/app/google-services.json` with the
   fresh download and re-check that it holds one client matching the
   application ID. Consider restricting the client API key to this Android
   app in Google Cloud; never download or commit a service-account key for
   the app.
2. Install a current build on a real Android device with Google Play
   services. Before opting in, confirm Settings shows both switches off.
3. Analytics: enable usage statistics, then use the app (open screens, make
   a local transfer) and look for the events in Analytics DebugView or
   Realtime. DebugView needs the debug flag for the package named above
   (`adb shell setprop debug.firebase.analytics.app <package>`; clear it
   afterwards with `adb shell setprop debug.firebase.analytics.app .none.`).
   Check that the parameters are only the allowlisted fields. Standard
   reports can lag well behind DebugView.
4. Crashlytics: open the Crashlytics console once so the project is set up,
   keep diagnostics on, and confirm a report arrives. AirLink ships no
   test-crash button, so a deliberate native crash needs a throwaway test
   build that is never distributed; a Dart error appears as a non-fatal with
   its type and sanitized frames. Native Flutter engine C/C++ symbolication
   is still not configured.
5. Messaging: enable update notifications, accept the Android 13+
   permission, send a test announcement to the `airlink_updates` topic, and
   check foreground and background delivery and that a tap only opens
   AirLink. Then turn updates off while online and confirm a further
   announcement is not delivered. Force-stopped apps and devices without
   Google Play services may not receive FCM at all.
6. Ads: publish the applicable Privacy & messaging message in AdMob, and
   verify the banner with test ads only.
7. Finally, turn both switches off, disconnect the internet, and confirm a
   local transfer still works end to end.

## iOS and other platforms

There is no Apple Firebase configuration in this repository: no
`GoogleService-Info.plist`, no Firebase SDK dependency and no iOS service
bridge, so iOS is **not** linked to Firebase and no configuration was
invented for it. Adding it is an owner decision and real work, not a file
drop: register the iOS app in the Firebase console, add the downloaded
plist, integrate the Firebase iOS SDK and an equivalent opt-in bridge with
the same privacy gates, and for notifications provide an APNs key and the
push entitlement through a paid Apple developer account. Until then, Apple
and desktop builds transfer files locally with no diagnostics, update
notifications or ads.
