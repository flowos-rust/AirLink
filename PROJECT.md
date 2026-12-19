# AirLink — project page

<img src="assets/airlink-icon.png" alt="AirLink paper-plane icon" width="128">

**Local file transfer without accounts, a VIP tier or a cloud relay.**
AirLink moves photos, videos, music, files, folders and readable Android apps, including split APK sets between devices on the same Wi-Fi network or hotspot. English is
the default; an explicit **العربية** button switches the whole layout to RTL.

This page is a draft kept in the repository. It is not a published website,
and nothing here claims a release, a store listing or a device test that has
not happened. The [README](README.md) is the detailed, authoritative
description, including every known limitation.

## How a transfer works

1. Open AirLink on both devices, on the same Wi-Fi or a hotspot, and keep the
   apps open.
2. On the **receiver**, open **Receive** to show its QR code.
3. On the **sender**, choose Photos, Videos, Music, Files or Apps, then tap
   **Scan receiver QR & send**. No link to paste and no numeric code between
   the two apps.
4. Approve the request on the receiver. Files travel directly between the
   devices over TLS, in verified chunks; only SHA-256-verified files are
   marked completed, and an unfinished queue can be resumed explicitly after scanning a fresh QR and receiver approval, reusing verified chunks already saved. No pairing secret is stored and there is no silent auto-resume.

Devices without AirLink can use the optional browser path described in the
README. That path is separate from app-to-app QR pairing.

## Privacy in one paragraph

File content never goes to a cloud service: transfers are local and need no
account. On Android only, AirLink shows a home-page banner ad and offers two
separate, off-by-default options — usage statistics/error reports and update
notifications. File names, file content, peer addresses and pairing secrets
are not sent; the exact allowlist and its limits are documented in
[FIREBASE-ADMOB.md](FIREBASE-ADMOB.md). Ads and those optional services need
internet; local transfers do not.

## Screenshots — status, honestly

**No screenshots are committed to this repository yet, and none are shown
here.** Invented or mocked-up images would misrepresent the app, so this page
waits for real renders.

They can be produced from the actual Flutter widget tree, in either of two
ways:

- **In CI (no local toolchain):** run the manual
  **Render AirLink project-page screenshots** workflow
  (`.github/workflows/screenshots.yml`) from the GitHub Actions tab. It
  renders `test/screenshots_test.dart` with Latin and Arabic fonts, checks
  that the three PNGs are real, and uploads them as an artifact. It commits
  and publishes nothing.
- **Locally**, with Flutter installed:

  ```sh
  AIRLINK_SCREENSHOT_DIR=screenshots \
  AIRLINK_SCREENSHOT_FONTS=/path/to/NotoSans-Regular.ttf\;/path/to/NotoSansArabic-Regular.ttf \
  flutter test test/screenshots_test.dart
  ```

  `AIRLINK_SCREENSHOT_FONTS` is a `;`-separated list; on Windows it may be
  omitted, in which case Segoe UI is used. Without a real font, Flutter tests
  draw placeholder boxes — never publish such an export.

The export contains exactly three images: `AirLink-phone-en.png`,
`AirLink-phone-ar.png` and `AirLink-desktop-ar.png`. Before adding them here,
the owner should open each one and confirm the text, Arabic shaping and RTL
layout look right. Their caption must stay truthful, for example:

> Rendered Flutter interface (home screen, no transfer in progress), produced
> by `test/screenshots_test.dart`. Not a photograph of a phone.

They show the home screen only, because the test starts the app without a
server, a paired device or a transfer. Send, Receive, QR scanning and
progress screens need a real device capture.

## Demo — instead of a fabricated video

There is no demo video yet. A truthful one takes two devices and a few
minutes; this script is what to record, unedited except for trimming dead
time (say so in the caption if you trim):

1. Show both devices on the same Wi-Fi, AirLink open, no account anywhere.
2. Receiver: open **Receive** and show the QR. Cover or blur the QR in the
   published video — it contains a short-lived pairing secret — or refresh
   the QR after recording.
3. Sender: pick a few photos and one large file, scan the QR, approve on the
   receiver.
4. Show the receiver's Activity screen with speed, remaining time and the
   verified state, then open a received file.
5. Optional: switch to العربية to show the RTL layout, and show Settings
   with diagnostics and update notifications still off by default.

Do not stage speeds, file sizes or a successful transfer that did not occur,
and state the devices, network and app version used.

## Status and limits

Configured targets, what has actually been built, and what still needs
hardware testing are listed under "Compatibility and remaining validation"
in the [README](README.md). In short: no hardware transfer matrix, throughput
or battery result is claimed; Apple builds need an Apple development machine
and signing identity; Firebase and ads are configured for Android only.
[RELEASE.md](RELEASE.md) is the checklist that must be completed before any
public release.
