import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../channel/params.dart';
import '../style/sf_symbol.dart';
import '../utils/glass_occlusion.dart';
import '../utils/icon_renderer.dart';
import '../utils/modal_hide_mixin.dart';
import '../utils/platform_view_guard.dart';
import '../utils/theme_helper.dart';
import '../utils/version_detector.dart';

/// The look of a [CNToolbarButton].
enum CNToolbarItemStyle {
  /// The standard look.
  plain,

  /// Filled with the tint: the toolbar's main action.
  prominent,
}

/// An item of a [CNToolbar]: a [CNToolbarButton] or a [CNToolbarSpace].
///
/// Ported from upstream cupertino_native_better v2.14 (`toolbar.dart`),
/// buttons and spaces only.
sealed class CNToolbarItem {
  const CNToolbarItem({this.id});

  /// Keeps the native item across rebuilds, so it is updated in place
  /// rather than replaced. Give one to every button.
  final String? id;

  String get _kind;
}

/// A toolbar button: an icon (an SF Symbol or a Flutter [IconData]) or a
/// text label.
///
/// [label] names the button for VoiceOver; a button without an icon shows
/// it as its title.
class CNToolbarButton extends CNToolbarItem {
  /// Creates a toolbar button.
  const CNToolbarButton({
    super.id,
    required this.label,
    this.icon,
    this.customIcon,
    this.enabled = true,
    this.style = CNToolbarItemStyle.plain,
    this.tint,
    this.onPressed,
  });

  /// What the button does, in words.
  final String label;

  /// An SF Symbol for the icon.
  final CNSymbol? icon;

  /// A Flutter icon for the icon, drawn to an image; used over [icon].
  final IconData? customIcon;

  /// Off: the button is dimmed and takes no taps.
  final bool enabled;

  /// Its look.
  final CNToolbarItemStyle style;

  /// Its colour, over the toolbar's [CNToolbar.tint].
  final Color? tint;

  /// Called when the button is tapped.
  final VoidCallback? onPressed;

  @override
  String get _kind => 'button';
}

/// Empty space between toolbar items.
class CNToolbarSpace extends CNToolbarItem {
  /// Space that takes the room left, pushing the items after it to the
  /// trailing edge.
  const CNToolbarSpace.flexible({super.id}) : flexible = true;

  /// A standard gap. On iOS 26 it also starts a new Liquid Glass group.
  const CNToolbarSpace.fixed({super.id}) : flexible = false;

  /// Whether the space is flexible.
  final bool flexible;

  @override
  String get _kind => flexible ? 'flexibleSpace' : 'fixedSpace';
}

/// A row of toolbar items: on iOS 26+, a native `UIToolbar` with Liquid
/// Glass (its buttons on shared glass capsules, a [CNToolbarSpace.fixed]
/// starting the next); elsewhere [fallback], or a plain row of Cupertino
/// buttons when none is given.
///
/// Lay it out where the toolbar goes, at [height]: a page's foot, or the
/// bottom of a page that rises with the keyboard, so it rides just over it.
class CNToolbar extends StatefulWidget {
  /// Creates a toolbar.
  const CNToolbar({
    super.key,
    required this.items,
    this.tint,
    this.height = 50,
    this.width,
    this.fallback,
    this.autoHideOnModal = true,
  });

  /// The items, leading to trailing.
  final List<CNToolbarItem> items;

  /// The colour of the buttons' icons and titles.
  final Color? tint;

  /// The toolbar's height.
  final double height;

  /// The native toolbar's width; null takes the width it's given. A
  /// platform view can't size itself to its items, so a toolbar that hugs
  /// a few buttons says how wide they are. [fallback] sizes itself.
  final double? width;

  /// What to draw where there's no native toolbar (before iOS 26, Android,
  /// a desktop); null draws a row of Cupertino buttons.
  final Widget? fallback;

  /// When true (default), takes the native view down while a modal sheet
  /// is over this page, so its glass doesn't show through the sheet.
  final bool autoHideOnModal;

  @override
  State<CNToolbar> createState() => _CNToolbarState();
}

class _CNToolbarState extends State<CNToolbar>
    with ModalHideMixin<CNToolbar>, GlassOcclusionMixin<CNToolbar> {
  @override
  bool get autoHideOnModal => widget.autoHideOnModal;

  @override
  MethodChannel? get platformViewChannel => _channel;

  MethodChannel? _channel;
  bool? _lastIsDark;

  /// The drawn [CNToolbarButton.customIcon]s, by glyph and colour.
  final Map<String, Uint8List> _icons = {};

  /// The creation payload, once every custom icon is drawn.
  Map<String, dynamic>? _created;

  bool get _native =>
      defaultTargetPlatform == TargetPlatform.iOS &&
      PlatformVersion.isIOS26OrLater;

  @override
  void initState() {
    super.initState();
    // The guard only matters where a native view is made.
    if (_native && !PlatformViewGuard.isReady) {
      PlatformViewGuard.ensureScheduled();
      PlatformViewGuard.readyNotifier.addListener(_onGuardReady);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_native) _refresh(create: _created == null);
  }

  @override
  void didUpdateWidget(CNToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_native) _refresh(create: false);
  }

  @override
  void dispose() {
    PlatformViewGuard.readyNotifier.removeListener(_onGuardReady);
    _channel?.setMethodCallHandler(null);
    _channel = null;
    super.dispose();
  }

  void _onGuardReady() {
    if (!mounted) return;
    PlatformViewGuard.readyNotifier.removeListener(_onGuardReady);
    setState(() {});
  }

  String _iconKey(IconData icon, Color? color) =>
      '${icon.fontFamily}:${icon.codePoint}:${color?.toARGB32()}';

  /// Draws the custom icons not drawn yet, then creates the native view
  /// ([create]) or sends it the new items.
  Future<void> _refresh({required bool create}) async {
    final isDark = ThemeHelper.isDark(context);
    for (final item in widget.items) {
      if (item is CNToolbarButton && item.customIcon != null) {
        final key = _iconKey(item.customIcon!, null);
        if (_icons.containsKey(key)) continue;
        // Drawn black and sent as a template: the toolbar tints it.
        final bytes = await iconDataToImageBytes(item.customIcon!, size: 22);
        if (bytes != null) _icons[key] = bytes;
      }
    }
    if (!mounted) return;
    final payload = _payload(isDark);
    if (create || _created == null) {
      setState(() => _created = payload);
      return;
    }
    final channel = _channel;
    if (channel == null) return;
    if (_lastIsDark != isDark) {
      _lastIsDark = isDark;
      channel
          .invokeMethod('setBrightness', {'isDark': isDark})
          .catchError((_) {});
    }
    channel.invokeMethod('setItems', payload).catchError((_) {});
  }

  Map<String, dynamic> _payload(bool isDark) => {
    'isDark': isDark,
    if (widget.tint != null) 'tint': resolveColorToArgb(widget.tint, context),
    'items': [
      for (final (index, item) in widget.items.indexed)
        {
          'kind': item._kind,
          'id': item.id ?? '$index',
          if (item is CNToolbarButton) ...{
            'label': item.label,
            'enabled': item.enabled,
            'style': item.style.name,
            if (item.tint != null)
              'tint': resolveColorToArgb(item.tint, context),
            if (_encodeImage(item) case final image?) 'image': image,
          },
        },
    ],
  };

  Map<String, dynamic>? _encodeImage(CNToolbarButton item) {
    if (item.customIcon case final icon?) {
      final bytes = _icons[_iconKey(icon, null)];
      if (bytes != null) return {'customIconBytes': bytes};
    }
    if (item.icon case final symbol?) return {'symbol': symbol.name};
    return null;
  }

  void _onCreated(int id) {
    final channel = MethodChannel('CNToolbar_$id');
    _channel = channel;
    _lastIsDark = ThemeHelper.isDark(context);
    channel.setMethodCallHandler((call) async {
      if (call.method != 'onButtonPressed') return null;
      final id = (call.arguments as Map?)?['id'];
      for (final (index, item) in widget.items.indexed) {
        if (item is CNToolbarButton && (item.id ?? '$index') == id) {
          if (item.enabled) item.onPressed?.call();
          break;
        }
      }
      return null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final created = _created;
    if (!_native ||
        isGlassOccluded ||
        !PlatformViewGuard.isReady ||
        created == null) {
      return SizedBox(
        height: widget.height,
        width: widget.fallback == null ? widget.width : null,
        child: widget.fallback ?? _FallbackToolbar(widget: widget),
      );
    }
    final hidden = maybeHiddenPlaceholder(
      height: widget.height,
      width: widget.width,
    );
    if (hidden != null) return hidden;
    return wrapWithModalInteractionGuard(
      SizedBox(
        height: widget.height,
        width: widget.width,
        child: UiKitView(
          viewType: 'CNToolbar',
          creationParams: created,
          creationParamsCodec: const StandardMessageCodec(),
          onPlatformViewCreated: _onCreated,
        ),
      ),
    );
  }
}

/// A plain row of the toolbar's items as Cupertino buttons, where there's
/// no native toolbar and no [CNToolbar.fallback].
class _FallbackToolbar extends StatelessWidget {
  const _FallbackToolbar({required this.widget});

  final CNToolbar widget;

  @override
  Widget build(BuildContext context) {
    final tint = widget.tint ?? CupertinoTheme.of(context).primaryColor;
    return Row(
      children: [
        for (final item in widget.items)
          switch (item) {
            CNToolbarSpace(flexible: true) => const Spacer(),
            CNToolbarSpace() => const SizedBox(width: 12),
            CNToolbarButton() => CupertinoButton(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              onPressed: item.enabled ? item.onPressed : null,
              child: item.customIcon != null
                  ? Icon(item.customIcon, color: item.tint ?? tint)
                  : Text(
                      item.label,
                      style: TextStyle(color: item.tint ?? tint),
                    ),
            ),
          },
      ],
    );
  }
}
