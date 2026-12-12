/// Naming and install notes for installed Android apps sent by AirLink.
///
/// A split-APK app is transferred as a *set* of real files in one folder:
/// `base.apk`, every installed split APK under its original file name, and
/// `INSTALL.txt`. AirLink never merges the parts into a fake single APK and
/// never re-signs anything, so each part keeps its original signature and is
/// verified by the normal per-file SHA-256 transfer path. Keeping the parts
/// as separate files also means no staging copy is made on the sender: the
/// installed APKs are hashed and streamed where Android already stores them.
///
/// This library is pure Dart (no I/O, no platform channels) so the naming
/// rules can be unit tested on any host. Every name produced here is a single
/// safe path component; the transfer core validates the joined relative path
/// again with `safeRelativePath` before anything is offered or written.
library;

import 'dart:convert';

/// One installed APK part as reported by the Android picker channel.
class ApkPart {
  const ApkPart({
    required this.path,
    required this.fileName,
    required this.size,
    required this.isBase,
  });

  /// Absolute path of the installed APK on the sender. Never transferred.
  final String path;

  /// Original file name, for example `split_config.arm64_v8a.apk`.
  final String fileName;
  final int size;
  final bool isBase;
}

final _unsafe = RegExp(r'[<>:"|?*\\/\x00-\x1f\x7f]');
final _spoofing = RegExp('[\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]');
final _reserved = RegExp(
  r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)',
  caseSensitive: false,
);
final _packageName = RegExp(r'^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$');

/// Turns an app label or file name into one safe path component.
///
/// Path separators, characters Windows and the transfer core reject, control
/// characters, and bidirectional-override characters that could disguise a
/// name are removed; whitespace is collapsed; trailing dots and spaces are
/// dropped; reserved Windows device names are escaped. The result is capped
/// at [maxRunes] runes so a label cannot push a component past filesystem
/// limits once suffixes are added, and at [maxBytes] UTF-8 bytes because
/// receiver filesystems limit bytes, not characters. Returns [fallback]
/// when nothing usable remains.
String safeComponent(
  String input, {
  String fallback = 'App',
  int maxRunes = 60,
  int maxBytes = 180,
}) {
  var value = input
      .replaceAll(_spoofing, '')
      .replaceAll(_unsafe, ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  value = _trimTail(value);
  if (value.runes.length > maxRunes) {
    value = _trimTail(String.fromCharCodes(value.runes.take(maxRunes)));
  }
  while (value.isNotEmpty && utf8.encode(value).length > maxBytes) {
    value = _trimTail(
      String.fromCharCodes(value.runes.take(value.runes.length - 1)),
    );
  }
  if (value.isEmpty || value == '.' || value == '..') return fallback;
  if (_reserved.hasMatch(value)) value = '${value}_';
  return value;
}

String _trimTail(String value) {
  var result = value.trim();
  // Leading dots would make a hidden or traversal-looking component, and
  // trailing dots or spaces are rejected by Windows and the transfer core.
  while (result.startsWith('.') || result.startsWith(' ')) {
    result = result.substring(1).trim();
  }
  while (result.endsWith('.') || result.endsWith(' ')) {
    result = result.substring(0, result.length - 1).trim();
  }
  return result;
}

/// The package name when it is a plausible Android package name, else null.
///
/// The value comes from `ApplicationInfo`, but it is still checked before it
/// becomes part of a folder name on the receiver.
String? safePackageName(String? input) {
  if (input == null || input.length > 150 || !_packageName.hasMatch(input)) {
    return null;
  }
  return input;
}

/// File name for an app that Android stores as one APK, e.g. `Notes.apk`.
String singleApkName(String label) => '${safeComponent(label)}.apk';

/// Folder that holds one split-APK set on the receiver.
///
/// The package name is included when known so two apps that share a label
/// cannot merge into one folder with colliding `base.apk` files, and so the
/// receiver can tell exactly which app the set belongs to.
String splitApkFolder(String label, String? packageName) {
  final package = safePackageName(packageName);
  final suffix = package == null ? ' (split APK)' : ' ($package) (split APK)';
  // Keep the whole folder component comfortably below 255-byte limits even
  // for a long Unicode label plus a long package name.
  final name = safeComponent(label, maxBytes: 220 - utf8.encode(suffix).length);
  return '$name$suffix';
}

/// Receiver-side file name for every part, in the order given.
///
/// The base APK is always `base.apk`. Split APKs keep their original file
/// names (`split_config.arm64_v8a.apk`, `split_config.xxhdpi.apk`, feature
/// splits and so on) because installers and people use those names to see
/// which ABI, density, language, or feature a part is for. A name that is
/// unsafe, is not an `.apk`, or collides with an earlier part (compared
/// case-insensitively, since some receiver filesystems are) gets a stable
/// generated or suffixed name instead of overwriting another part.
List<String> apkPartNames(List<ApkPart> parts) {
  final used = <String>{};
  final names = <String>[];
  var generated = 0;
  for (final part in parts) {
    String candidate;
    if (part.isBase) {
      candidate = 'base.apk';
    } else {
      // Only the final component may survive, whichever separator was used.
      final leaf = part.fileName.split(RegExp(r'[/\\]')).last;
      final stem = leaf.toLowerCase().endsWith('.apk')
          ? leaf.substring(0, leaf.length - 4)
          : '';
      final safe = stem.isEmpty
          ? ''
          : safeComponent(stem, fallback: '', maxRunes: 100);
      candidate = safe.isEmpty ? 'split-${++generated}.apk' : '$safe.apk';
    }
    var name = candidate;
    var suffix = 2;
    while (!used.add(name.toLowerCase())) {
      name = '${candidate.substring(0, candidate.length - 4)}-${suffix++}.apk';
    }
    names.add(name);
  }
  return names;
}

/// Relative transfer paths for a split-APK set, notes file included last.
List<String> splitApkPaths(
  String label,
  String? packageName,
  List<ApkPart> parts,
) {
  final folder = splitApkFolder(label, packageName);
  return [
    for (final name in apkPartNames(parts)) '$folder/$name',
    '$folder/INSTALL.txt',
  ];
}

/// Contents of `INSTALL.txt`, written in English and Arabic.
///
/// This is deliberately explicit about the limits: a split set is not a
/// single tappable APK, and the splits Android installed on the sender may
/// not match another device.
String splitApkInstallNotes(
  String label,
  String? packageName,
  List<String> partNames,
) {
  final name = safeComponent(label);
  final package = safePackageName(packageName) ?? 'unknown';
  final parts = partNames.map((part) => '  - $part').join('\n');
  return '''
$name - split APK set
Package: $package
Parts (${partNames.length}):
$parts

Android installed this app as several APK files, and AirLink transferred
all of them unchanged. There is no single APK to tap: installing base.apk
alone will fail or produce a broken app.

To install, give the whole set to an installer that supports split APKs,
for example a split-APK installer app (choose every .apk in this folder),
or from a computer:

  adb install-multiple base.apk split_*.apk

Limits:
- The splits are the ones Android chose for the sending device. ABI
  (for example arm64_v8a), screen-density, and language splits may not
  match this device, and Android may refuse the set or the app may lack
  resources. Feature splits that were not installed on the sender are
  not included, so the app may try to download them.
- Every part must come from the same app version and signature. Do not
  mix folders from different transfers. If the app is already installed
  from another source, Android may refuse an update with a different
  signature or a lower version.
- AirLink did not modify or re-sign these files and cannot grant install
  permission. Only install apps you trust; the receiving device decides
  whether installs from your chosen installer are allowed.

$name - مجموعة APK مقسّمة
الحزمة: $package
الأجزاء (${partNames.length}):
$parts

ثبّت Android هذا التطبيق على عدة ملفات APK، وقد نقل AirLink جميعها دون
تغيير. لا يوجد ملف APK واحد للنقر عليه: تثبيت base.apk وحده سيفشل أو
ينتج تطبيقًا معطّلًا.

للتثبيت، أعطِ المجموعة كاملة لمثبّت يدعم APK المقسّمة، مثل تطبيق تثبيت
APK المقسّمة (اختر كل ملفات .apk في هذا المجلد)، أو من حاسوب:

  adb install-multiple base.apk split_*.apk

القيود:
- الأجزاء هي التي اختارها Android للجهاز المرسِل. قد لا تناسب أجزاء
  المعمارية (مثل arm64_v8a) وكثافة الشاشة واللغة هذا الجهاز، وقد يرفض
  Android المجموعة أو تنقص التطبيق موارد. أجزاء الميزات غير المثبتة على
  المرسِل غير مشمولة، فقد يحاول التطبيق تنزيلها.
- يجب أن تكون كل الأجزاء من إصدار التطبيق وتوقيعه نفسهما. لا تخلط
  مجلدات من عمليات نقل مختلفة. إذا كان التطبيق مثبتًا من مصدر آخر، فقد
  يرفض Android تحديثًا بتوقيع مختلف أو إصدار أقدم.
- لم يعدّل AirLink هذه الملفات ولم يعد توقيعها، ولا يستطيع منح إذن
  التثبيت. ثبّت فقط التطبيقات التي تثق بها؛ الجهاز المستقبِل هو من
  يقرر السماح بالتثبيت من المثبّت الذي تختاره.
''';
}
