import 'dart:convert';

import 'package:flutter/services.dart';

// The user-configurable desktop shortcuts.
//
// Every action the desktop build offers has a stable id, a default binding and
// a human readable label (the label comes from l10n at render time, keyed by
// the action id). A binding is a small serializable value: a logical key plus
// modifier flags. `parseBinding` reads the stored form (`ctrl+alt+shift+meta+<keyId>`)
// and `formatBinding` writes it back.
//
// Stored form examples:
//   "escape"                 a single key
//   "alt+arrowLeft"          a key with modifiers
//   "ctrl+shift+keyA"        several modifiers
// The key token is the `LogicalKeyboardKey.keyId` in hex (stable across
// releases and independent of the keyboard layout's labels) or a named
// constant for the common keys, so the stored value stays readable.
//
// Actions are grouped by the page they belong to; the router asks the top page
// which action a key maps to (see `DesktopKeyScope`), so two pages may share
// the same default key without fighting (Space is "open" in the browser and
// "play/pause" in the player).
enum DesktopAction {
  // global (work at every level, including dialogs)
  back('back', 'escape'),
  backAlt('backAlt', 'alt+arrowLeft'),
  fullScreen('fullScreen', 'f11'),
  refresh('refresh', 'f5'),
  refreshAlt('refreshAlt', 'ctrl+keyR'),
  shortcutsHelp('shortcutsHelp', 'f1'),
  // browser
  focusUp('focusUp', 'arrowUp'),
  focusDown('focusDown', 'arrowDown'),
  focusLeft('focusLeft', 'arrowLeft'),
  focusRight('focusRight', 'arrowRight'),
  open('open', 'enter'),
  selectToggle('selectToggle', 'space'),
  selectAll('selectAll', 'ctrl+keyA'),
  rename('rename', 'f2'),
  delete('delete', 'delete'),
  forward('forward', 'alt+arrowRight'),
  parent('parent', 'alt+arrowUp'),
  // viewer
  viewerPrev('viewerPrev', 'arrowLeft'),
  viewerNext('viewerNext', 'arrowRight'),
  viewerFirst('viewerFirst', 'home'),
  viewerLast('viewerLast', 'end'),
  viewerAutoFlip('viewerAutoFlip', 'space'),
  viewerImmersive('viewerImmersive', 'keyI'),
  viewerSave('viewerSave', 'keyS'),
  viewerReveal('viewerReveal', 'keyO'),
  viewerCopyLink('viewerCopyLink', 'keyC'),
  viewerZoomIn('viewerZoomIn', 'equal'),
  viewerZoomOut('viewerZoomOut', 'minus'),
  viewerZoomFit('viewerZoomFit', 'digit0'),
  // video
  videoPlayPause('videoPlayPause', 'space'),
  videoPlayPauseAlt('videoPlayPauseAlt', 'keyK'),
  videoSeekBack('videoSeekBack', 'arrowLeft'),
  videoSeekForward('videoSeekForward', 'arrowRight'),
  videoVolumeUp('videoVolumeUp', 'arrowUp'),
  videoVolumeDown('videoVolumeDown', 'arrowDown'),
  videoMute('videoMute', 'keyM'),
  videoSlower('videoSlower', 'bracketLeft'),
  videoFaster('videoFaster', 'bracketRight'),
  videoFullScreen('videoFullScreen', 'keyF'),
  videoList('videoList', 'keyO'),
  videoRetry('videoRetry', 'shift+keyR');

  final String id;
  final String defaultBinding;

  new(this.id, this.defaultBinding);

  static DesktopAction? byId(String id) {
    for (final action in values) {
      if (action.id == id) return action;
    }
    return null;
  }

  // Shift is a step modifier for the video seek keys (plain 5 s, Shift 1 s),
  // so those bindings match with or without Shift held.
  bool get ignoresShift => this == videoSeekBack || this == videoSeekForward;

  // the action's group, for the settings page
  DesktopActionGroup get group => switch (this) {
    back || backAlt || fullScreen || refresh || refreshAlt || shortcutsHelp || forward || parent => DesktopActionGroup.global,
    focusUp || focusDown || focusLeft || focusRight || open || selectToggle || selectAll || rename || delete => DesktopActionGroup.browser,
    viewerPrev || viewerNext || viewerFirst || viewerLast || viewerAutoFlip || viewerImmersive || viewerSave || viewerReveal || viewerCopyLink || viewerZoomIn || viewerZoomOut || viewerZoomFit => DesktopActionGroup.viewer,
    videoPlayPause || videoPlayPauseAlt || videoSeekBack || videoSeekForward || videoVolumeUp || videoVolumeDown || videoMute || videoSlower || videoFaster || videoFullScreen || videoList || videoRetry => DesktopActionGroup.video,
  };
}

enum DesktopActionGroup { global, browser, viewer, video }

// One key combination: the logical key plus the modifier flags. `matches` is
// what the router calls for every key event; it compares the logical key and
// requires the exact modifier set, so `ctrl+R` never fires on a plain `R`.
class ShortcutBinding {
  final LogicalKeyboardKey key;
  final bool control;
  final bool shift;
  final bool alt;
  final bool meta;

  const new(this.key, {this.control = false, this.shift = false, this.alt = false, this.meta = false});

  bool get hasModifiers => control || shift || alt || meta;

  // `ignoreShift` lets Shift act as a step modifier on top of a binding (the
  // video seek keys: plain = 5 s, Shift = 1 s) without failing the match.
  bool matches(KeyEvent event, HardwareKeyboard keyboard, {bool ignoreShift = false}) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;
    if (event.logicalKey != key) return false;
    if (!ignoreShift && keyboard.isShiftPressed != shift) return false;
    return keyboard.isControlPressed == control && keyboard.isAltPressed == alt && keyboard.isMetaPressed == meta;
  }

  // The stored token: `ctrl+alt+shift+meta+<key>`.
  String toStorage() {
    final parts = <String>[
      if (control) 'ctrl',
      if (alt) 'alt',
      if (shift) 'shift',
      if (meta) 'meta',
      _keyToken(key),
    ];
    return parts.join('+');
  }

  // Human readable form for menus and the settings page: `Ctrl+Alt+A`,
  // `Alt+←`, `Space`, `F5`.
  String toLabel() {
    final parts = <String>[
      if (control) 'Ctrl',
      if (alt) 'Alt',
      if (shift) 'Shift',
      if (meta) 'Meta',
      _keyLabel(key),
    ];
    return parts.join('+');
  }

  @override
  bool operator ==(Object other) => other is ShortcutBinding && other.key == key && other.control == control && other.shift == shift && other.alt == alt && other.meta == meta;

  @override
  int get hashCode => Object.hash(key, control, shift, alt, meta);

  @override
  String toString() => toStorage();
}

// Named keys keep the stored value readable; everything else is the key id in
// hex (`0x...`), which round-trips through `LogicalKeyboardKey.findKeyByKeyId`.
const Map<String, LogicalKeyboardKey> _namedKeys = {
  'escape': LogicalKeyboardKey.escape,
  'enter': LogicalKeyboardKey.enter,
  'numpadEnter': LogicalKeyboardKey.numpadEnter,
  'space': LogicalKeyboardKey.space,
  'tab': LogicalKeyboardKey.tab,
  'backspace': LogicalKeyboardKey.backspace,
  'delete': LogicalKeyboardKey.delete,
  'insert': LogicalKeyboardKey.insert,
  'home': LogicalKeyboardKey.home,
  'end': LogicalKeyboardKey.end,
  'pageUp': LogicalKeyboardKey.pageUp,
  'pageDown': LogicalKeyboardKey.pageDown,
  'arrowUp': LogicalKeyboardKey.arrowUp,
  'arrowDown': LogicalKeyboardKey.arrowDown,
  'arrowLeft': LogicalKeyboardKey.arrowLeft,
  'arrowRight': LogicalKeyboardKey.arrowRight,
  'equal': LogicalKeyboardKey.equal,
  'minus': LogicalKeyboardKey.minus,
  'numpadAdd': LogicalKeyboardKey.numpadAdd,
  'numpadSubtract': LogicalKeyboardKey.numpadSubtract,
  'bracketLeft': LogicalKeyboardKey.bracketLeft,
  'bracketRight': LogicalKeyboardKey.bracketRight,
  'comma': LogicalKeyboardKey.comma,
  'period': LogicalKeyboardKey.period,
  'slash': LogicalKeyboardKey.slash,
  'semicolon': LogicalKeyboardKey.semicolon,
  'quote': LogicalKeyboardKey.quote,
  'backslash': LogicalKeyboardKey.backslash,
  'backquote': LogicalKeyboardKey.backquote,
  'f1': LogicalKeyboardKey.f1,
  'f2': LogicalKeyboardKey.f2,
  'f3': LogicalKeyboardKey.f3,
  'f4': LogicalKeyboardKey.f4,
  'f5': LogicalKeyboardKey.f5,
  'f6': LogicalKeyboardKey.f6,
  'f7': LogicalKeyboardKey.f7,
  'f8': LogicalKeyboardKey.f8,
  'f9': LogicalKeyboardKey.f9,
  'f10': LogicalKeyboardKey.f10,
  'f11': LogicalKeyboardKey.f11,
  'f12': LogicalKeyboardKey.f12,
  'digit0': LogicalKeyboardKey.digit0,
  'digit1': LogicalKeyboardKey.digit1,
  'digit2': LogicalKeyboardKey.digit2,
  'digit3': LogicalKeyboardKey.digit3,
  'digit4': LogicalKeyboardKey.digit4,
  'digit5': LogicalKeyboardKey.digit5,
  'digit6': LogicalKeyboardKey.digit6,
  'digit7': LogicalKeyboardKey.digit7,
  'digit8': LogicalKeyboardKey.digit8,
  'digit9': LogicalKeyboardKey.digit9,
  'keyA': LogicalKeyboardKey.keyA,
  'keyB': LogicalKeyboardKey.keyB,
  'keyC': LogicalKeyboardKey.keyC,
  'keyD': LogicalKeyboardKey.keyD,
  'keyE': LogicalKeyboardKey.keyE,
  'keyF': LogicalKeyboardKey.keyF,
  'keyG': LogicalKeyboardKey.keyG,
  'keyH': LogicalKeyboardKey.keyH,
  'keyI': LogicalKeyboardKey.keyI,
  'keyJ': LogicalKeyboardKey.keyJ,
  'keyK': LogicalKeyboardKey.keyK,
  'keyL': LogicalKeyboardKey.keyL,
  'keyM': LogicalKeyboardKey.keyM,
  'keyN': LogicalKeyboardKey.keyN,
  'keyO': LogicalKeyboardKey.keyO,
  'keyP': LogicalKeyboardKey.keyP,
  'keyQ': LogicalKeyboardKey.keyQ,
  'keyR': LogicalKeyboardKey.keyR,
  'keyS': LogicalKeyboardKey.keyS,
  'keyT': LogicalKeyboardKey.keyT,
  'keyU': LogicalKeyboardKey.keyU,
  'keyV': LogicalKeyboardKey.keyV,
  'keyW': LogicalKeyboardKey.keyW,
  'keyX': LogicalKeyboardKey.keyX,
  'keyY': LogicalKeyboardKey.keyY,
  'keyZ': LogicalKeyboardKey.keyZ,
};

String _keyToken(LogicalKeyboardKey key) {
  for (final entry in _namedKeys.entries) {
    if (entry.value == key) return entry.key;
  }
  return '0x${key.keyId.toRadixString(16)}';
}

String _keyLabel(LogicalKeyboardKey key) {
  const labels = {
    'escape': 'Esc',
    'enter': 'Enter',
    'numpadEnter': 'Num Enter',
    'space': 'Space',
    'tab': 'Tab',
    'backspace': 'Backspace',
    'delete': 'Del',
    'insert': 'Ins',
    'home': 'Home',
    'end': 'End',
    'pageUp': 'PageUp',
    'pageDown': 'PageDown',
    'arrowUp': '↑',
    'arrowDown': '↓',
    'arrowLeft': '←',
    'arrowRight': '→',
    'equal': '=',
    'minus': '-',
    'numpadAdd': 'Num +',
    'numpadSubtract': 'Num -',
    'bracketLeft': '[',
    'bracketRight': ']',
    'comma': ',',
    'period': '.',
    'slash': '/',
    'semicolon': ';',
    'quote': "'",
    'backslash': '\\',
    'backquote': '`',
  };
  final token = _keyToken(key);
  final mapped = labels[token];
  if (mapped != null) return mapped;
  if (token.startsWith('digit')) return token.substring(5);
  if (token.startsWith('key')) return token.substring(3);
  if (token.startsWith('f')) return token.toUpperCase();
  final label = key.keyLabel;
  return label.isEmpty ? token : label;
}

// Parses the stored form. Returns null for a malformed or unknown value, so
// the caller can fall back to the default binding.
ShortcutBinding? parseShortcutBinding(String? stored) {
  if (stored == null) return null;
  final parts = stored.split('+').where((part) => part.isNotEmpty).toList();
  if (parts.isEmpty) return null;
  var control = false, shift = false, alt = false, meta = false;
  LogicalKeyboardKey? key;
  for (var i = 0; i < parts.length; i++) {
    final token = parts[i];
    final isLast = i == parts.length - 1;
    switch (token) {
      case 'ctrl':
        if (isLast) return null;
        control = true;
      case 'alt':
        if (isLast) return null;
        alt = true;
      case 'shift':
        if (isLast) return null;
        shift = true;
      case 'meta':
        if (isLast) return null;
        meta = true;
      default:
        if (!isLast) return null;
        key = _namedKeys[token] ?? _parseHexKey(token);
        if (key == null) return null;
    }
  }
  if (key == null) return null;
  return ShortcutBinding(key, control: control, shift: shift, alt: alt, meta: meta);
}

LogicalKeyboardKey? _parseHexKey(String token) {
  if (!token.startsWith('0x')) return null;
  final id = int.tryParse(token.substring(2), radix: 16);
  if (id == null) return null;
  // `findKeyByKeyId` only knows the predefined constants; a key id that is not
  // in the table (an unusual keyboard's key) is reconstructed as is.
  return LogicalKeyboardKey.findKeyByKeyId(id) ?? LogicalKeyboardKey(id);
}

// Reads a stored override map (`{actionId: binding}`) and resolves every action
// to its binding: a stored value wins, otherwise the action's default. Unknown
// actions and malformed values are ignored.
Map<DesktopAction, ShortcutBinding> resolveShortcutBindings(String? storedJson) {
  Map<String, String> overrides = const {};
  if (storedJson != null && storedJson.isNotEmpty) {
    try {
      final decoded = jsonDecode(storedJson);
      if (decoded is Map) {
        overrides = {
          for (final entry in decoded.entries)
            if (entry.key is String && entry.value is String) entry.key as String: entry.value as String,
        };
      }
    } catch (_) {
      // a corrupt value falls back to the defaults entirely
    }
  }
  final result = <DesktopAction, ShortcutBinding>{};
  for (final action in DesktopAction.values) {
    final stored = overrides[action.id];
    result[action] = parseShortcutBinding(stored) ?? parseShortcutBinding(action.defaultBinding)!;
  }
  return result;
}

// Serializes only the actions that differ from their default, so a future
// default change reaches users who never customized that action.
String encodeShortcutBindings(Map<DesktopAction, ShortcutBinding> bindings) {
  final overrides = <String, String>{};
  for (final action in DesktopAction.values) {
    final binding = bindings[action];
    if (binding == null) continue;
    final defaultValue = parseShortcutBinding(action.defaultBinding);
    if (binding != defaultValue) overrides[action.id] = binding.toStorage();
  }
  return jsonEncode(overrides);
}

// Whether `binding` for `action` collides with another action's binding. A
// global action applies everywhere (so it collides with any other action), a
// page action only collides within its own page group (Space is "open" in the
// browser and "play/pause" in the player, which is intended).
DesktopAction? shortcutConflict(DesktopAction action, ShortcutBinding binding, Map<DesktopAction, ShortcutBinding> bindings) {
  final global = action.group == DesktopActionGroup.global;
  for (final other in DesktopAction.values) {
    if (other == action) continue;
    if (bindings[other] != binding) continue;
    if (global || other.group == DesktopActionGroup.global || other.group == action.group) return other;
  }
  return null;
}
