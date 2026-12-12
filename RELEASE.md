# AirLink release checklist

Nothing in this repository publishes a release. CI builds **test-signed,
test-ads** Android APKs as a workflow artifact only, and the Android release
build type currently uses the local debug signing key. That artifact is for
testing; it must not be uploaded to a store or presented as a signed public
release. No signing key, keystore password or service-account credential
belongs in this repository or in a workflow file.

## 1. Version and notes

- [ ] Bump `version:` in `pubspec.yaml` (both the name and the `+` build
      number). The CI artifact name is read from there.
- [ ] Update the version shown in the app (`lib/main.dart`) and any version
      named in `README.md` / `FIREBASE-ADMOB.md` so all four agree.
- [ ] Write release notes that list only what was actually built and tested,
      and repeat the known limitations that still apply.

## 2. Automated verification

- [ ] `flutter pub get --enforce-lockfile`, `flutter analyze`, `flutter test`
- [ ] `dart test` in `packages/airlink_core`, plus
      `node tool/gateway_hash_test.cjs`
- [ ] Green **Verify and build AirLink Android** workflow run for the exact
      commit being released, including `tool/verify_release_apk.py` against
      the optimized APKs.
- [ ] Record the commit SHA and the `SHA256SUMS.txt` from the CI artifact.
      Checksums identify a file; they do not prove who built it.

CI runs on pushes to `main` and on manual dispatch. A branch that has not had
a workflow run has not been verified by CI, however green `main` is.

## 3. Real-device verification (not covered by tests)

- [ ] Two-device transfer on real hardware: QR pairing, approval, photos,
      a large file, interruption and resume, cancel, and the browser path.
- [ ] Camera and media permission flows, including denied and
      partially-granted photo access.
- [ ] Arabic RTL and large text on a phone.
- [ ] Firebase and ads on a device, following the owner checklist in
      `FIREBASE-ADMOB.md`: an Analytics event seen in DebugView, a Crashlytics
      report received, an FCM announcement delivered in foreground and
      background, and diagnostics/updates verified off by default and after
      being turned off again.
- [ ] Local transfer with the internet disconnected, and with Firebase/AdMob
      unreachable.
- [ ] Test ads on every test device. Never click your own production ads.

## 4. Signing and store requirements (owner only)

- [ ] Create a private release keystore outside the repository, back it up
      securely, and configure release signing locally or through the store's
      own signing service. Losing it can mean losing the ability to update
      the app. Do not commit it and do not paste its passwords into CI logs,
      issues or chats.
- [ ] Confirm the final application ID before the first store upload; it
      cannot be changed afterwards, and it must still match the Firebase
      Android client configuration.
- [ ] Build the store artifact (for Play, an app bundle) with production ad
      units — not the CI test-ads artifact — and verify it installs and
      starts on a device.
- [ ] Privacy policy URL, store data-safety / privacy declarations that match
      `FIREBASE-ADMOB.md` (optional diagnostics, update notifications, ads;
      no file content, names, peer addresses or pairing secrets), and the
      AdMob Privacy & messaging message published for the app.
- [ ] Store screenshots taken from real renders or real devices, captioned
      truthfully (see `PROJECT.md`); no mocked-up screens or invented speeds.
- [ ] iOS/macOS, if released: Apple development machine, signing identity,
      and a separate decision about Firebase — no Apple Firebase
      configuration or SDK integration exists in this repository.

## 5. Publishing (owner only, deliberately not automated)

- [ ] Tag the released commit and publish the release/store submission
      manually, after the boxes above are checked for that commit.
- [ ] Only then send an update announcement to the `airlink_updates` topic,
      if wanted. The notification opens AirLink; it cannot install anything.
- [ ] Keep the artifact, checksums, workflow run and device-test notes with
      the release record.
