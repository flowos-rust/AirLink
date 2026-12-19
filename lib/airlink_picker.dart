import 'dart:io';
import 'air_icon.dart';
import 'app_bundle.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;

class PickerFile {
  const PickerFile(
    this.path,
    this.name,
    this.size, {
    this.id,
    this.category,
    this.label,
    this.packageName,
    this.parts = 1,
  });
  final String path, name;
  final int size;
  final String? id, category;

  /// Installed-app facts from Android, used to name a split-APK set.
  /// [parts] is the base APK plus every installed split; [size] is their
  /// total, so the list shows what will actually be transferred.
  final String? label, packageName;
  final int parts;
  String get key => id ?? path;
  String get kind {
    if (category != null) return category!;
    final ext = p.extension(name).toLowerCase();
    if (['.apk', '.apks', '.xapk'].contains(ext)) return 'apps';
    if ([
      '.jpg',
      '.jpeg',
      '.png',
      '.gif',
      '.webp',
      '.heic',
      '.bmp',
    ].contains(ext)) {
      return 'photos';
    }
    if (['.mp4', '.mkv', '.mov', '.webm', '.avi', '.m4v'].contains(ext)) {
      return 'videos';
    }
    if (['.mp3', '.wav', '.aac', '.ogg', '.flac', '.m4a'].contains(ext)) {
      return 'music';
    }
    if ([
      '.pdf',
      '.doc',
      '.docx',
      '.txt',
      '.xls',
      '.xlsx',
      '.ppt',
      '.pptx',
      '.csv',
      '.rtf',
    ].contains(ext)) {
      return 'documents';
    }
    return 'other';
  }
}

class AirLinkPicker extends StatefulWidget {
  const AirLinkPicker({
    super.key,
    required this.arabic,
    this.initialCategory = 'all',
  });
  final bool arabic;
  final String initialCategory;
  @override
  State<AirLinkPicker> createState() => _AirLinkPickerState();
}

class _AirLinkPickerState extends State<AirLinkPicker> {
  static const channel = MethodChannel('app.airlink.airlink/picker');
  static const green = Color(0xFFB2FF40), panel = Color(0xFF171C16);
  final items = <String, PickerFile>{};
  final chosen = <String, PickerFile>{};
  final search = TextEditingController();
  final appIcons = <String, Future<Uint8List?>>{};
  String tab = 'all';
  bool loading = true, preparing = false;
  String? error;
  String tr(String en, String ar) => widget.arabic ? ar : en;

  @override
  void initState() {
    super.initState();
    tab = widget.initialCategory;
    load(request: tab != 'apps');
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> load({bool request = false}) async {
    if (preparing) return;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      if (Platform.isAndroid) {
        if (request) await channel.invokeMethod<void>('requestAccess');
        final rows = await channel.invokeListMethod<dynamic>('list') ?? [];
        final next = <String, PickerFile>{};
        for (final row in rows) {
          final map = Map<Object?, Object?>.from(row as Map);
          final item = PickerFile(
            '',
            map['name'] as String,
            map['size'] as int,
            id: map['id'] as String,
            category: map['category'] as String?,
            label: map['label'] as String?,
            packageName: map['packageName'] as String?,
            parts: map['parts'] as int? ?? 1,
          );
          next[item.key] = item;
        }
        if (!mounted) return;
        setState(() {
          items.removeWhere((_, f) => f.id != null);
          items.addAll(next);
          chosen.removeWhere((k, f) => f.id != null && !next.containsKey(k));
        });
      } else {
        final dirs = <Directory>[];
        final documents = await getApplicationDocumentsDirectory();
        dirs.add(Directory(p.join(documents.path, 'AirLink Received')));
        if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
          final downloads = await getDownloadsDirectory();
          if (downloads != null) dirs.add(downloads);
        }
        final next = <String, PickerFile>{};
        for (final dir in dirs) {
          if (!await dir.exists()) continue;
          await for (final file in dir.list(followLinks: false)) {
            if (file is File) {
              final item = PickerFile(
                file.path,
                p.basename(file.path),
                await file.length(),
              );
              next[item.key] = item;
              if (next.length >= 10000) break;
            }
          }
        }
        if (mounted) setState(() => items.addAll(next));
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => error = tr(
            'Could not load files. Try again or import from device.',
            'تعذر تحميل الملفات. أعد المحاولة أو استورد من الجهاز.',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> importFiles() async {
    if (loading || preparing) return;
    setState(() => loading = true);
    try {
      final result = await FilePicker.pickFiles();
      final imported = <PickerFile>[];
      for (final f in result) {
        if (f.path == null) continue;
        imported.add(PickerFile(f.path!, f.name, await File(f.path!).length()));
      }
      if (!mounted) return;
      setState(() {
        for (final item in imported) {
          items[item.key] = item;
          chosen[item.key] = item;
        }
      });
    } catch (_) {
      if (mounted) {
        setState(() => error = tr('Import failed.', 'فشل الاستيراد.'));
      }
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> finish() async {
    if (chosen.isEmpty || preparing) return;
    setState(() {
      preparing = true;
      error = null;
    });
    try {
      final selected = chosen.values.toList();
      final ids = selected
          .where((f) => f.id != null)
          .map((f) => f.id!)
          .toList();
      // One row per real file: media have one, a split-APK app has one per
      // installed part, base first.
      final staged = <String, List<Map<Object?, Object?>>>{};
      if (ids.isNotEmpty) {
        final rows =
            await channel.invokeListMethod<dynamic>('prepare', ids) ?? [];
        for (final row in rows) {
          final map = Map<Object?, Object?>.from(row as Map);
          staged.putIfAbsent(map['id'] as String, () => []).add(map);
        }
      }
      final result = <PickerFile>[];
      for (final f in selected) {
        if (f.id == null) {
          result.add(f);
          continue;
        }
        final rows = staged[f.id];
        if (rows == null || rows.isEmpty) {
          throw StateError('File unavailable');
        }
        final parts = [
          for (final row in rows)
            if (row['part'] != null)
              ApkPart(
                path: row['path'] as String,
                fileName: row['fileName'] as String? ?? '',
                size: row['size'] as int? ?? 0,
                isBase: row['part'] == 'base',
              ),
        ];
        if (parts.isEmpty) {
          result.add(
            PickerFile(
              rows.first['path'] as String,
              f.name,
              f.size,
              category: f.category,
            ),
          );
        } else if (parts.length == 1) {
          result.add(
            PickerFile(
              parts.single.path,
              singleApkName(f.label ?? f.name),
              parts.single.size,
              category: f.category,
            ),
          );
        } else {
          // A set, never a fake single APK: base, every split under its
          // original name, and install notes, all in one folder. Each file
          // keeps the normal hashing, resume, and verification path.
          if (parts.length != f.parts ||
              parts.where((part) => part.isBase).length != 1) {
            throw StateError('App changed; refresh files');
          }
          final label = f.label ?? f.name;
          final paths = splitApkPaths(label, f.packageName, parts);
          for (var i = 0; i < parts.length; i++) {
            result.add(
              PickerFile(
                parts[i].path,
                paths[i],
                parts[i].size,
                category: 'apps',
              ),
            );
          }
          final notes = await _installNotes(
            splitApkInstallNotes(label, f.packageName, apkPartNames(parts)),
          );
          result.add(
            PickerFile(
              notes.path,
              paths.last,
              await notes.length(),
              category: 'apps',
            ),
          );
        }
      }
      if (mounted) Navigator.pop(context, result);
    } catch (_) {
      if (mounted) {
        setState(
          () => error = tr(
            'Unable to read selected files. Check access and storage.',
            'تعذر قراءة الملفات المحددة. تحقق من الصلاحيات والمساحة.',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => preparing = false);
    }
  }

  /// The only staged file of a split set; the APKs themselves are read
  /// where Android installed them. Kept in application support, not the
  /// system temp folder, so a persisted resume queue still finds this exact
  /// INSTALL.txt after a kill or restart. If the installed app itself is
  /// updated, the queue's size/hash check leaves its changed parts pending
  /// instead of sending different bytes.
  Future<File> _installNotes(String contents) async {
    final support = await getApplicationSupportDirectory();
    final parent = Directory(p.join(support.path, 'split-apk-notes'));
    await parent.create(recursive: true);
    final dir = await parent.createTemp('airlink-split-');
    final file = File(p.join(dir.path, 'INSTALL.txt'));
    await file.writeAsString(contents, flush: true);
    return file;
  }

  String bytes(int n) => n >= 1073741824
      ? '${(n / 1073741824).toStringAsFixed(1)} GB'
      : n >= 1048576
      ? '${(n / 1048576).toStringAsFixed(1)} MB'
      : n >= 1024
      ? '${(n / 1024).toStringAsFixed(1)} KB'
      : '$n B';
  Widget fileIcon(PickerFile file) {
    final fallback = AirIcon(icon(file.kind), color: green);
    if (!(file.id?.startsWith('app:') ?? false)) return fallback;
    var future = appIcons[file.id!];
    if (future == null) {
      if (appIcons.length >= 256) appIcons.remove(appIcons.keys.first);
      future = channel
          .invokeMethod<Uint8List>('icon', file.id)
          .catchError((_) => null);
      appIcons[file.id!] = future;
    }
    return SizedBox(
      width: 44,
      height: 44,
      child: FutureBuilder<Uint8List?>(
        future: future,
        builder: (context, snapshot) {
          final bytes = snapshot.data;
          if (bytes == null || bytes.isEmpty) return fallback;
          return Image.memory(
            bytes,
            fit: BoxFit.contain,
            cacheWidth: 96,
            errorBuilder: (_, _, _) => fallback,
          );
        },
      ),
    );
  }

  IconData icon(String kind) => switch (kind) {
    'apps' => Icons.apps_rounded,
    'photos' => Icons.image_outlined,
    'videos' => Icons.movie_outlined,
    'music' => Icons.headphones_rounded,
    'documents' => Icons.description_outlined,
    _ => Icons.insert_drive_file_outlined,
  };
  @override
  Widget build(BuildContext context) {
    final categories = <(String, String, IconData)>[
      ('all', tr('Files', 'الملفات'), Icons.folder_open),
      ('apps', tr('Apps', 'التطبيقات'), Icons.apps_rounded),
      ('music', tr('Music', 'الأغاني'), Icons.headphones_rounded),
      ('documents', tr('Documents', 'المستندات'), Icons.description_outlined),
      ('photos', tr('Photos', 'الصور'), Icons.image_outlined),
      ('videos', tr('Videos', 'الفيديوهات'), Icons.movie_outlined),
      ('other', tr('Other', 'أخرى'), Icons.more_horiz),
    ];
    final q = search.text.toLowerCase().trim();
    final visible = items.values
        .where(
          (f) =>
              (tab == 'all' || f.kind == tab) &&
              f.name.toLowerCase().contains(q),
        )
        .toList();
    final total = chosen.values.fold<int>(0, (n, f) => n + f.size);
    return PopScope(
      canPop: !preparing,
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            onPressed: preparing ? null : () => Navigator.pop(context),
            icon: const AirIcon(Icons.close),
          ),
          title: Text(
            tab == 'apps'
                ? tr('Select apps', 'اختيار التطبيقات')
                : tr('Select files', 'اختيار الملفات'),
          ),
          actions: [
            IconButton(
              tooltip: tr('Refresh / access', 'تحديث / الصلاحيات'),
              onPressed: loading || preparing
                  ? null
                  : () => load(request: true),
              icon: const AirIcon(Icons.refresh),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: TextField(
                  controller: search,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    prefixIcon: const AirIcon(Icons.search),
                    hintText: tr('Search files', 'بحث عن الملفات'),
                  ),
                ),
              ),
              SizedBox(
                height: 54,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  children: [
                    for (final (key, label, symbol) in categories)
                      Padding(
                        padding: const EdgeInsetsDirectional.only(end: 8),
                        child: ChoiceChip(
                          label: Text(label),
                          avatar: AirIcon(symbol, size: 17),
                          selected: tab == key,
                          onSelected: preparing
                              ? null
                              : (_) => setState(() => tab = key),
                        ),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    TextButton(
                      onPressed: loading || preparing || visible.isEmpty
                          ? null
                          : () => setState(() {
                              final all = visible.every(
                                (f) => chosen.containsKey(f.key),
                              );
                              for (final file in visible) {
                                if (all) {
                                  chosen.remove(file.key);
                                } else {
                                  chosen[file.key] = file;
                                }
                              }
                            }),
                      child: Text(
                        visible.isNotEmpty &&
                                visible.every((f) => chosen.containsKey(f.key))
                            ? tr('Deselect all', 'إلغاء تحديد الكل')
                            : tr('Select all', 'تحديد الكل'),
                      ),
                    ),
                    Text('${visible.length} ${tr('files', 'ملف')}'),
                    TextButton.icon(
                      onPressed: loading || preparing ? null : importFiles,
                      icon: const AirIcon(Icons.add),
                      label: Text(tr('Import files', 'استيراد ملفات')),
                    ),
                  ],
                ),
              ),
              if (loading || preparing) const LinearProgressIndicator(),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    error!,
                    style: const TextStyle(color: Colors.orange),
                  ),
                ),
              Expanded(
                child: visible.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            loading
                                ? tr('Loading files…', 'جارٍ تحميل الملفات…')
                                : tr(
                                    'No files here. Allow access or import from your device.',
                                    'لا توجد ملفات هنا. امنح الصلاحية أو استورد من جهازك.',
                                  ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        itemCount: visible.length,
                        itemBuilder: (_, i) {
                          final f = visible[i],
                              checked = chosen.containsKey(visible[i].key);
                          return Card(
                            color: panel,
                            margin: const EdgeInsets.only(bottom: 8),
                            child: CheckboxListTile(
                              checkboxShape: const CircleBorder(),
                              secondary: fileIcon(f),
                              title: Text(
                                f.name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                f.parts > 1
                                    ? '${bytes(f.size)} · ${f.parts} '
                                          '${tr('parts · split APK', 'أجزاء · APK مقسّمة')}'
                                    : bytes(f.size),
                              ),
                              value: checked,
                              onChanged: preparing
                                  ? null
                                  : (v) => setState(() {
                                      if (v == true) {
                                        chosen[f.key] = f;
                                      } else {
                                        chosen.remove(f.key);
                                      }
                                    }),
                            ),
                          );
                        },
                      ),
              ),
              if (tab == 'apps')
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Text(
                    tr(
                      'Apps Android installed in several parts are sent as one folder with base.apk, every split, and INSTALL.txt. They need a split-APK installer and may not match another device.',
                      'التطبيقات المثبتة على عدة أجزاء تُرسل مجلدًا واحدًا فيه base.apk وكل الأجزاء وINSTALL.txt. تحتاج مثبّت APK مقسّمة وقد لا تناسب جهازًا آخر.',
                    ),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${chosen.length} ${tr('selected', 'محدد')} · ${bytes(total)}',
                      ),
                    ),
                    FilledButton.icon(
                      onPressed: loading || preparing || chosen.isEmpty
                          ? null
                          : finish,
                      icon: const AirIcon(Icons.arrow_forward),
                      label: Text(
                        preparing
                            ? tr('Preparing…', 'جارٍ التجهيز…')
                            : tr('Next', 'التالي'),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
