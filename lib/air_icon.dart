import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// App-owned vector icons. No glyph lookup or icon font is needed at runtime.
class AirIcon extends StatelessWidget {
  const AirIcon(
    this.icon, {
    super.key,
    this.color,
    this.size,
    this.textDirection,
  });
  final IconData icon;
  final Color? color;
  final double? size;
  final TextDirection? textDirection;

  @override
  Widget build(BuildContext context) {
    final theme = IconTheme.of(context);
    final resolved = color ?? theme.color ?? Colors.white;
    final dimension = size ?? theme.size ?? 24;
    final path = _paths[icon] ?? _file;
    return SvgPicture.string(
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">$path</svg>',
      width: dimension,
      height: dimension,
      colorFilter: ColorFilter.mode(resolved, BlendMode.srcIn),
      excludeFromSemantics: true,
    );
  }

  static const _file =
      '<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8Z"/><path d="M14 2v6h6"/>';
  static const _folder =
      '<path d="M3 6a2 2 0 0 1 2-2h5l2 3h7a2 2 0 0 1 2 2v10H3Z"/>';
  static const _shield =
      '<path d="m12 3 8 3v6c0 5-8 9-8 9s-8-4-8-9V6Z"/><path d="m8 12 3 3 5-6"/>';
  static const _qr =
      '<path d="M3 9V3h6m6 0h6v6M3 15v6h6m6 0h6v-6"/><path d="M7 7h3v3H7zm7 0h3v3h-3zM7 14h3v3H7zm7 0h3v3h-3z"/>';
  static final _paths = <IconData, String>{
    Icons.send_rounded:
        '<path d="m22 2-7 20-4-9-9-4 20-7Z"/><path d="m22 2-11 11"/>',
    Icons.add: '<path d="M12 5v14M5 12h14"/>',
    Icons.close: '<path d="m6 6 12 12M6 18 18 6"/>',
    Icons.chevron_left: '<path d="m15 5-7 7 7 7"/>',
    Icons.chevron_right: '<path d="m9 5 7 7-7 7"/>',
    Icons.arrow_back: '<path d="m12 4-8 8 8 8M4 12h16"/>',
    Icons.arrow_drop_down: '<path d="m6 9 6 6 6-6"/>',
    Icons.refresh: '<path d="M20 7a9 9 0 1 0 1 8M20 2v6h-6"/>',
    Icons.copy:
        '<rect x="8" y="8" width="13" height="13" rx="2"/><path d="M16 8V3H3v13h5"/>',
    Icons.qr_code: _qr,
    Icons.qr_code_scanner: _qr,
    Icons.shield_outlined: _shield,
    Icons.verified_outlined: _shield,
    Icons.lock_outline:
        '<rect x="5" y="10" width="14" height="11" rx="3"/><path d="M8 10V7a4 4 0 0 1 8 0v3M12 14v3"/>',
    Icons.folder_outlined: _folder,
    Icons.create_new_folder_outlined: _folder,
    Icons.insert_drive_file_outlined: _file,
    Icons.download: '<path d="M12 3v12m-5-5 5 5 5-5M4 17v4h16v-4"/>',
    Icons.upload: '<path d="M12 17V3m-5 5 5-5 5 5M4 17v4h16v-4"/>',
    Icons.pause: '<path d="M8 4v16M16 4v16"/>',
    Icons.play_arrow: '<path d="m8 4 12 8-12 8Z"/>',
    Icons.verified: _shield,
    Icons.apps_rounded:
        '<rect x="3" y="3" width="6" height="6" rx="1"/><rect x="15" y="3" width="6" height="6" rx="1"/><rect x="3" y="15" width="6" height="6" rx="1"/><rect x="15" y="15" width="6" height="6" rx="1"/>',
    Icons.image_outlined:
        '<rect x="3" y="3" width="18" height="18" rx="3"/><path d="m3 17 5-5 4 4 4-6 5 7"/><circle cx="8" cy="8" r="1"/>',
    Icons.movie_outlined:
        '<rect x="3" y="3" width="18" height="18" rx="3"/><path d="M3 9h18M7 3l4 6m3-6 4 6"/>',
    Icons.headphones_rounded:
        '<path d="M4 14V11a8 8 0 0 1 16 0v3"/><rect x="3" y="12" width="5" height="9" rx="2"/><rect x="16" y="12" width="5" height="9" rx="2"/>',
    Icons.description_outlined: _file,
    Icons.folder_open: _folder,
    Icons.more_horiz:
        '<circle cx="5" cy="12" r="1"/><circle cx="12" cy="12" r="1"/><circle cx="19" cy="12" r="1"/>',
    Icons.search: '<circle cx="10" cy="10" r="7"/><path d="m15 15 6 6"/>',
    Icons.arrow_forward: '<path d="M4 12h16m-7-7 7 7-7 7"/>',
    Icons.language:
        '<circle cx="12" cy="12" r="9"/><ellipse cx="12" cy="12" rx="4" ry="9"/><path d="M3 12h18"/>',
    Icons.speed:
        '<path d="M4 19a10 10 0 1 1 16 0M12 13l5-5"/><circle cx="12" cy="13" r="1"/>',
    Icons.wifi:
        '<path d="M3 8a15 15 0 0 1 18 0M6 12a10 10 0 0 1 12 0m-9 4a5 5 0 0 1 6 0M12 20h.01"/>',
    Icons.devices:
        '<rect x="2" y="3" width="16" height="13" rx="2"/><path d="M7 20h6M10 16v4"/><rect x="16" y="9" width="6" height="13" rx="1"/>',
    Icons.photo_library_outlined:
        '<rect x="3" y="3" width="18" height="18" rx="4"/><circle cx="8" cy="8" r="1.5"/><path d="m3 17 5-5 4 4 4-6 5 7"/>',
    Icons.videocam_outlined:
        '<rect x="3" y="5" width="13" height="14" rx="3"/><path d="m16 10 5-4v12l-5-4"/>',
    Icons.music_note_outlined:
        '<path d="M9 18V5l11-2v13M9 9l11-2"/><ellipse cx="6" cy="18" rx="3" ry="3"/><ellipse cx="17" cy="16" rx="3" ry="3"/>',
    Icons.check: '<path d="m5 12 4 4L19 6"/>',
    Icons.home_outlined: '<path d="m3 10 9-8 9 8v11H3ZM9 21V12h6v9"/>',
    Icons.circle:
        '<circle cx="12" cy="12" r="7" fill="currentColor" stroke="none"/>',
    Icons.north_east: '<path d="M5 19 19 5M5 5h14v14"/>',
    Icons.north_east_rounded: '<path d="M5 19 19 5M5 5h14v14"/>',
    Icons.south_west: '<path d="M19 5 5 19M5 5v14h14"/>',
    Icons.south_west_rounded: '<path d="M19 5 5 19M5 5v14h14"/>',
    Icons.history_rounded: '<path d="M3 10a9 9 0 1 1 1 7M3 3v7h7M12 7v5l4 3"/>',
    Icons.wifi_rounded:
        '<path d="M3 8a15 15 0 0 1 18 0M6 12a10 10 0 0 1 12 0m-9 4a5 5 0 0 1 6 0M12 20h.01"/>',
    Icons.tune_rounded:
        '<path d="M3 6h7m4 0h7M3 12h12m4 0h2M3 18h2m4 0h12"/><circle cx="12" cy="6" r="2"/><circle cx="17" cy="12" r="2"/><circle cx="7" cy="18" r="2"/>',
    Icons.history: '<path d="M3 10a9 9 0 1 1 1 7M3 3v7h7M12 7v5l4 3"/>',
    Icons.settings_outlined:
        '<circle cx="12" cy="12" r="4"/><path d="m9 3-1 3-3 1v3l-2 2 2 2v3l3 1 1 3h6l1-3 3-1v-3l2-2-2-2V7l-3-1-1-3Z"/>',
    Icons.open_in_new:
        '<path d="M14 4h6v6M20 4 11 13M9 5H5a1 1 0 0 0-1 1v13a1 1 0 0 0 1 1h13a1 1 0 0 0 1-1v-4"/>',
    Icons.share_outlined:
        '<circle cx="6" cy="12" r="3"/><circle cx="18" cy="5" r="3"/><circle cx="18" cy="19" r="3"/><path d="m8.6 10.6 6.8-4.2M8.6 13.4l6.8 4.2"/>',
    Icons.delete_outline:
        '<path d="M4 6h16M9 6V4h6v2M6 6l1 15h10l1-15M10 11v6M14 11v6"/>',
    Icons.link:
        '<path d="m10 7 2-2a5 5 0 0 1 7 7l-3 3M14 17l-2 2a5 5 0 0 1-7-7l3-3m0 7 8-8"/>',
  };
}
