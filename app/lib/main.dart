import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:path_provider/path_provider.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';

import 'api.dart';
import 'controller.dart';
import 'version.dart';
import 'log.dart';
import 'packs.dart';
import 'store.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final docs = await getApplicationDocumentsDirectory();
    if (Platform.isLinux) {
      // Keep one stable data dir across package updates: ~/.local/share.
      // Older builds stored data under ~/Documents; copy it once.
      migrateLegacyData(docs.path, dataDirPath());
    } else {
      setDataDirOverride(docs.path);
    }
  } catch (_) {}
  AppLog.init(dataDirPath());
  AppLog.i('app', 'start v$appVersion+$appBuild on ${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
  FlutterError.onError = (details) {
    AppLog.e('flutter', details.exceptionAsString(), details.stack);
    FlutterError.presentError(details);
  };
  ui.PlatformDispatcher.instance.onError = (error, stack) {
    AppLog.e('platform', '$error', error, stack);
    return true;
  };
  final store = AppStore(dataDirPath())..load();
  final repo = ModelRepo(modelsDirPath());
  final controller = DictationController(
    store: store,
    repo: repo,
    libPath: findLibrary(),
    modelsDir: modelsDirPath(),
  );
  if (!Platform.isAndroid && !Platform.isIOS) {
    await windowManager.ensureInitialized();
    final s = store.settings;
    final hasSize = s.windowWidth != null && s.windowHeight != null;
    final hasPos = s.windowX != null && s.windowY != null;
    final options = WindowOptions(
      size: hasSize ? Size(s.windowWidth!, s.windowHeight!) : const Size(1100, 720),
      center: !hasPos,
      skipTaskbar: false,
    );
    await windowManager.waitUntilReadyToShow(options, () async {
      await windowManager.setPreventClose(true);
      await windowManager.show();
      await windowManager.focus();
      if (hasPos) {
        await windowManager.setPosition(Offset(s.windowX!, s.windowY!));
      }
    });
    _WindowGeometrySaver(store);
  }
  if (!Platform.isAndroid) await startSocketServer(controller);
  runApp(DictationApp(controller: controller));
}

/// The global shortcut runs `dictate toggle`, which sends one line here.
Future<void> startSocketServer(DictationController controller) async {
  final dir =
      Platform.environment['XDG_RUNTIME_DIR'] ?? Directory.systemTemp.path;
  final path = '$dir/system-dictation.sock';
  try {
    final old = File(path);
    if (old.existsSync()) old.deleteSync();
  } catch (_) {}
  try {
    final server = await ServerSocket.bind(
        InternetAddress(path, type: InternetAddressType.unix), 0);
    server.listen((socket) {
      socket.write('ok\n');
      socket.close();
      unawaited(controller.toggle(viaShortcut: true));
    });
  } catch (_) {
    // The app still works without the global shortcut.
  }
}

class _WindowGeometrySaver extends WindowListener {
  final AppStore store;
  Timer? _debounce;

  _WindowGeometrySaver(this.store) {
    windowManager.addListener(this);
  }

  void _scheduleSave() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 600), _save);
  }

  Future<void> _save() async {
    try {
      final size = await windowManager.getSize();
      final pos = await windowManager.getPosition();
      store.settings.windowWidth = size.width;
      store.settings.windowHeight = size.height;
      store.settings.windowX = pos.dx;
      store.settings.windowY = pos.dy;
      store.saveSettings();
      AppLog.i('window', 'saved ${size.width}x${size.height} @ ${pos.dx},${pos.dy}');
    } catch (e, st) {
      AppLog.w('window', 'save failed: $e', e, st);
    }
  }

  @override
  void onWindowMoved() => _scheduleSave();

  @override
  void onWindowResized() => _scheduleSave();

  @override
  void onWindowClose() {
    _debounce?.cancel();
    unawaited(_save().then((_) => windowManager.destroy()));
  }
}

class DictationApp extends StatelessWidget {
  final DictationController controller;
  const DictationApp({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF2DD4A7);
    final theme = ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      fontFamily: 'Vazirmatn',
      colorScheme: ColorScheme.fromSeed(
        seedColor: seed,
        brightness: Brightness.dark,
        surface: const Color(0xFF131820),
      ),
      scaffoldBackgroundColor: const Color(0xFF0C1015),
      cardTheme: CardThemeData(
        color: const Color(0xFF151B24),
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: const BorderSide(color: Color(0xFF222B36)),
        ),
      ),
      snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
    );
    return MaterialApp(
      title: 'Samim Offline Dictation',
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (context, child) =>
          Directionality(textDirection: TextDirection.rtl, child: child!),
      home: HomePage(controller: controller),
    );
  }
}

class HomePage extends StatefulWidget {
  final DictationController controller;
  const HomePage({super.key, required this.controller});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _index = 0;
  bool _collapsed = false;
  bool _manualCollapse = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Keep the rail narrow on common laptop windows; the user can expand it.
    if (!_manualCollapse) {
      _collapsed = MediaQuery.sizeOf(context).width < 1000;
    }
  }

  bool get _isCollapsed => _collapsed;
  static const _titles = ['دیکته', 'زبان‌ها', 'تاریخچه', 'تنظیمات', 'درباره'];
  static const _destinations = [
    NavigationRailDestination(
      icon: Icon(Icons.mic_none),
      selectedIcon: Icon(Icons.mic),
      label: Text('دیکته'),
    ),
    NavigationRailDestination(
      icon: Icon(Icons.cloud_download_outlined),
      selectedIcon: Icon(Icons.cloud_download),
      label: Text('زبان‌ها'),
    ),
    NavigationRailDestination(
      icon: Icon(Icons.history),
      label: Text('تاریخچه'),
    ),
    NavigationRailDestination(
      icon: Icon(Icons.tune),
      label: Text('تنظیمات'),
    ),
    NavigationRailDestination(
      icon: Icon(Icons.info_outline),
      selectedIcon: Icon(Icons.info),
      label: Text('درباره'),
    ),
  ];
  static const _drawerDestinations = [
    NavigationDrawerDestination(
      icon: Icon(Icons.mic_none),
      selectedIcon: Icon(Icons.mic),
      label: Text('دیکته'),
    ),
    NavigationDrawerDestination(
      icon: Icon(Icons.cloud_download_outlined),
      selectedIcon: Icon(Icons.cloud_download),
      label: Text('زبان‌ها'),
    ),
    NavigationDrawerDestination(
      icon: Icon(Icons.history),
      label: Text('تاریخچه'),
    ),
    NavigationDrawerDestination(
      icon: Icon(Icons.tune),
      label: Text('تنظیمات'),
    ),
    NavigationDrawerDestination(
      icon: Icon(Icons.info_outline),
      selectedIcon: Icon(Icons.info),
      label: Text('درباره'),
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final pages = <Widget>[
          DictateView(
              controller: controller,
              onOpenModels: () => setState(() => _index = 1)),
          ModelsView(controller: controller),
          HistoryView(
            controller: controller,
            onEdit: () => setState(() => _index = 0),
          ),
          SettingsView(controller: controller),
          AboutView(controller: controller),
        ];
        final narrow = MediaQuery.sizeOf(context).width < 680;
        if (narrow) {
          return Scaffold(
            appBar: AppBar(
              backgroundColor: const Color(0xFF0F141B),
              elevation: 0,
              title: Text(_titles[_index]),
              actions: const [
                Padding(
                  padding: EdgeInsetsDirectional.only(end: 14),
                  child: _BrandMark(size: 34),
                ),
              ],
            ),
            drawer: NavigationDrawer(
              backgroundColor: const Color(0xFF0F141B),
              selectedIndex: _index,
              onDestinationSelected: (i) {
                Navigator.of(context).pop();
                setState(() => _index = i);
              },
              children: const [
                Padding(
                  padding: EdgeInsets.fromLTRB(22, 22, 22, 14),
                  child: Row(
                    children: [
                      _BrandMark(),
                      SizedBox(width: 10),
                      Text('دیکته',
                          style: TextStyle(
                              fontSize: 18, fontWeight: FontWeight.w800)),
                    ],
                  ),
                ),
                ..._drawerDestinations,
              ],
            ),
            body: SafeArea(child: pages[_index]),
          );
        }
        return Scaffold(
          body: SafeArea(
            child: Row(
              children: [
                Expanded(child: pages[_index]),
                AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOut,
                  width: _isCollapsed ? 76 : 184,
                  decoration: const BoxDecoration(
                    color: Color(0xFF0F141B),
                    border: Border(
                      left: BorderSide(color: Color(0xFF1B232D)),
                    ),
                  ),
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(8, 14, 8, 4),
                        child: Row(
                          mainAxisAlignment: _isCollapsed
                              ? MainAxisAlignment.center
                              : MainAxisAlignment.start,
                          children: [
                            if (!_isCollapsed) ...[
                              const _BrandMark(size: 34),
                              const SizedBox(width: 8),
                              const Expanded(
                                child: Text('دیکته',
                                    style: TextStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w700)),
                              ),
                            ],
                            IconButton(
                              tooltip: _isCollapsed
                                  ? 'نمایش منو'
                                  : 'پنهان کردن منو',
                              icon: Icon(_isCollapsed ? Icons.menu : Icons.menu_open,
                                  size: 20),
                              onPressed: () => setState(() {
                                _manualCollapse = true;
                                _collapsed = !_isCollapsed;
                              }),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: NavigationRail(
                          backgroundColor: Colors.transparent,
                          extended: !_isCollapsed,
                          minWidth: 64,
                          minExtendedWidth: 184,
                          selectedIndex: _index,
                          onDestinationSelected: (i) => setState(() => _index = i),
                          labelType:
                              _isCollapsed ? NavigationRailLabelType.all : null,
                          destinations: _destinations,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _BrandMark extends StatelessWidget {
  final double size;
  const _BrandMark({this.size = 40});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Color(0xFF2DD4A7), Color(0xFF0EA5E9)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(size * 0.3),
      ),
      child: Icon(Icons.graphic_eq, color: const Color(0xFF06121C), size: size * 0.52),
    );
  }
}

class DictateView extends StatefulWidget {
  final DictationController controller;
  final VoidCallback onOpenModels;
  const DictateView(
      {super.key, required this.controller, required this.onOpenModels});

  @override
  State<DictateView> createState() => _DictateViewState();
}

class _DictateViewState extends State<DictateView> {
  final TextEditingController _text = TextEditingController();
  final FocusNode _fieldFocus = FocusNode();
  String _applied = '';
  bool _applying = false;
  final List<String> _undoStack = <String>[];
  final List<String> _redoStack = <String>[];
  String _lastUndoText = '';

  DictationController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.addListener(_sync);
    _text.addListener(_onTextValueChanged);
    _fieldFocus.onKeyEvent = _handleArrowKey;
    _lastUndoText = _text.text;
    _apply(force: true);
  }

  @override
  void dispose() {
    c.removeListener(_sync);
    _text.removeListener(_onTextValueChanged);
    _fieldFocus.dispose();
    _text.dispose();
    super.dispose();
  }

  void _sync() {
    _apply();
    if (mounted) setState(() {});
  }

  void _onTextValueChanged() {
    if (_applying) return;
    c.updateSelection(_text.selection);
  }

  void _apply({bool force = false}) {
    final desired = c.committed;
    if (force || desired != _applied) {
      var sel = c.selection;
      if (!sel.isValid) {
        sel = TextSelection.collapsed(offset: desired.length);
      }
      sel = TextSelection(
        baseOffset: sel.baseOffset.clamp(0, desired.length),
        extentOffset: sel.extentOffset.clamp(0, desired.length),
      );
      _applying = true;
      try {
        _text.value = TextEditingValue(text: desired, selection: sel);
      } finally {
        _applying = false;
      }
      _applied = desired;
    }
  }

  void _clear() {
    _undoStack.add(_lastUndoText);
    _redoStack.clear();
    _lastUndoText = '';
    _applied = '';
    _applying = true;
    try {
      _text.clear();
    } finally {
      _applying = false;
    }
    c.clearText();
  }

  Future<void> _pasteFromClipboard() async {
    if (_text.text != _lastUndoText) {
      _undoStack.add(_lastUndoText);
      _redoStack.clear();
      _lastUndoText = _text.text;
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final clip = data?.text ?? '';
    if (clip.isEmpty) return;
    final value = _text.value;
    final text = value.text;
    final sel = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: text.length);
    final start = sel.start.clamp(0, text.length);
    final end = sel.end.clamp(0, text.length);
    final newText = text.replaceRange(start, end, clip);
    final newOffset = start + clip.length;
    _applying = true;
    try {
      _text.value = TextEditingValue(
        text: newText,
        selection: TextSelection.collapsed(offset: newOffset),
      );
    } finally {
      _applying = false;
    }
    _applied = newText;
    _lastUndoText = newText;
    c.editText(newText);
  }

  void _undo() {
    if (_undoStack.isEmpty) return;
    final prev = _undoStack.removeLast();
    _redoStack.add(_lastUndoText);
    _applying = true;
    try {
      _text.value = TextEditingValue(
        text: prev,
        selection: TextSelection.collapsed(offset: prev.length),
      );
    } finally {
      _applying = false;
    }
    _lastUndoText = prev;
    _applied = prev;
    c.editText(prev);
  }

  void _redo() {
    if (_redoStack.isEmpty) return;
    final next = _redoStack.removeLast();
    _undoStack.add(_lastUndoText);
    _applying = true;
    try {
      _text.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
    } finally {
      _applying = false;
    }
    _lastUndoText = next;
    _applied = next;
    c.editText(next);
  }

  void _onEdited(String value) {
    if (value != _lastUndoText) {
      _undoStack.add(_lastUndoText);
      _redoStack.clear();
      _lastUndoText = value;
    }
    _applied = value;
    c.editText(value);
  }

  /// Arrow keys in the RTL box must move the cursor in the visual direction.
  KeyEventResult _handleArrowKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final ctrl = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    // Ctrl+Z undoes the last text change.
    if (ctrl && key == LogicalKeyboardKey.keyZ &&
        !HardwareKeyboard.instance.isShiftPressed) {
      _undo();
      return KeyEventResult.handled;
    }
    // Ctrl+Y (or Ctrl+Shift+Z) redoes.
    if (ctrl &&
        (key == LogicalKeyboardKey.keyY ||
            (key == LogicalKeyboardKey.keyZ &&
                HardwareKeyboard.instance.isShiftPressed))) {
      _redo();
      return KeyEventResult.handled;
    }
    // Shift+Insert pastes the clipboard at the cursor.
    if (key == LogicalKeyboardKey.insert &&
        (HardwareKeyboard.instance.isShiftPressed)) {
      unawaited(_pasteFromClipboard());
      return KeyEventResult.handled;
    }
    if (key != LogicalKeyboardKey.arrowLeft &&
        key != LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.ignored;
    }
    // In RTL, visual left is forward in the logical text order.
    final forward = key == LogicalKeyboardKey.arrowLeft;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    final word = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    _moveSelection(forward: forward, shift: shift, byWord: word);
    return KeyEventResult.handled;
  }

  void _moveSelection({
    required bool forward,
    required bool shift,
    required bool byWord,
  }) {
    final value = _text.value;
    final text = value.text;
    final len = text.length;
    var sel = value.selection;
    if (!sel.isValid) sel = TextSelection.collapsed(offset: len);
    final base = sel.baseOffset.clamp(0, len);
    final extent = sel.extentOffset.clamp(0, len);
    if (!shift && !sel.isCollapsed) {
      // Collapse to the visual edge in the pressed direction.
      _setFieldSelection(
          TextSelection.collapsed(offset: forward ? sel.end : sel.start));
      return;
    }
    final from = shift ? extent : base;
    final next = byWord
        ? _wordBoundary(text, from, forward)
        : _charStep(text, from, forward);
    _setFieldSelection(shift
        ? TextSelection(baseOffset: base, extentOffset: next)
        : TextSelection.collapsed(offset: next));
  }

  int _charStep(String text, int offset, bool forward) {
    if (forward) {
      if (offset >= text.length) return text.length;
      final first = text.codeUnitAt(offset);
      if (first >= 0xD800 && first <= 0xDBFF && offset + 1 < text.length) {
        final second = text.codeUnitAt(offset + 1);
        if (second >= 0xDC00 && second <= 0xDFFF) return offset + 2;
      }
      return offset + 1;
    }
    if (offset <= 0) return 0;
    if (offset >= 2) {
      final second = text.codeUnitAt(offset - 1);
      final first = text.codeUnitAt(offset - 2);
      if (first >= 0xD800 && first <= 0xDBFF && second >= 0xDC00 && second <= 0xDFFF) {
        return offset - 2;
      }
    }
    return offset - 1;
  }

  bool _isSpace(int unit) {
    if (unit == 32 || unit == 9 || unit == 10 || unit == 13 || unit == 0xA0) {
      return true;
    }
    return RegExp(r'\s').hasMatch(String.fromCharCode(unit));
  }

  int _wordBoundary(String text, int offset, bool forward) {
    final len = text.length;
    var i = offset;
    if (forward) {
      while (i < len && _isSpace(text.codeUnitAt(i))) {
        i++;
      }
      while (i < len && !_isSpace(text.codeUnitAt(i))) {
        i++;
      }
      return i;
    }
    while (i > 0 && _isSpace(text.codeUnitAt(i - 1))) {
      i--;
    }
    while (i > 0 && !_isSpace(text.codeUnitAt(i - 1))) {
      i--;
    }
    return i;
  }

  void _setFieldSelection(TextSelection sel) {
    final value = _text.value;
    if (!value.selection.isValid) return;
    _text.value = value.copyWith(selection: sel, composing: TextRange.empty);
  }

  @override
  Widget build(BuildContext context) {
    final busy = c.loading || c.preparing;
    final installed = c.installedPackFor(c.lang);
    final s = c.store.settings;
    final status = c.recording
        ? 'در حال ضبط… برای پایان روی دکمه بزنید'
        : busy
            ? 'در حال آماده‌سازی مدل…'
            : 'برای شروع دیکته روی دکمه بزنید';
    return LayoutBuilder(
      builder: (context, constraints) {
        final boxMinHeight =
            (constraints.maxHeight - 390).clamp(190.0, 1400.0);
        return ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text('دیکته آفلاین صمیم',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                ),
                _Chip(
                  icon: installed == null ? Icons.error_outline : Icons.offline_bolt,
                  text: installed == null
                      ? 'مدل نصب نیست'
                      : '${langLabel(c.lang)} • آفلاین',
                  color: installed == null
                      ? const Color(0xFFFFB86B)
                      : const Color(0xFF2DD4A7),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                _MicButton(
                  size: s.micSize,
                  recording: c.recording,
                  busy: busy,
                  enabled: installed != null,
                  onTap: () => c.recording ? c.stop() : c.start(),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(status,
                      textAlign: TextAlign.right,
                      style: const TextStyle(
                          color: Color(0xFF9AA7B5), fontSize: 14)),
                ),
              ],
            ),
            if (c.recording || c.livePreview.isNotEmpty) ...[
              const SizedBox(height: 12),
              _LivePreviewCard(controller: c),
            ],
            if (c.error != null) ...[
              const SizedBox(height: 18),
              _ErrorCard(text: c.error!),
            ],
            if (installed == null) ...[
              const SizedBox(height: 18),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Row(
                    children: [
                      const Icon(Icons.download_for_offline_outlined,
                          color: Color(0xFF2DD4A7)),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Text(
                            'برای شروع، یک بستهٔ زبان را دانلود کنید. دانلود یک بار انجام می‌شود و بعد از آن بدون اینترنت کار می‌کند.'),
                      ),
                      const SizedBox(width: 12),
                      FilledButton(
                          onPressed: widget.onOpenModels, child: const Text('زبان‌ها')),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text('متن',
                              style: TextStyle(
                                  fontSize: 14, fontWeight: FontWeight.w700)),
                        ),
                        if (_text.text.isNotEmpty)
                          IconButton(
                            tooltip: 'کپی',
                            icon: const Icon(Icons.copy_all_outlined),
                            onPressed: () {
                              Clipboard.setData(ClipboardData(text: _text.text));
                              _toast(context, 'متن کپی شد');
                            },
                          ),
                        IconButton(
                          tooltip: 'پاک کردن',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: _text.text.isEmpty ? null : _clear,
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Container(
                      width: double.infinity,
                      constraints: BoxConstraints(minHeight: boxMinHeight),
                      padding: EdgeInsets.fromLTRB(
                          s.boxPadding, s.boxPadding, s.boxPadding, s.boxPadding),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0E131A),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFF1F2833)),
                      ),
                      child: TextField(
                        focusNode: _fieldFocus,
                        controller: _text,
                        onChanged: _onEdited,
                        maxLines: null,
                        minLines: 5,
                        textAlign: TextAlign.right,
                        textDirection: TextDirection.rtl,
                        keyboardType: TextInputType.multiline,
                        cursorColor: const Color(0xFF2DD4A7),
                        style: TextStyle(
                          fontSize: s.fontSize,
                          height: s.lineHeight,
                          color: const Color(0xFFE9F0F7),
                          fontFamily: 'Vazirmatn',
                        ),
                        decoration: const InputDecoration(
                          hintText: 'متن شما این‌جا می‌آید…',
                          hintStyle: TextStyle(color: Color(0xFF5B6775)),
                          border: InputBorder.none,
                          isDense: true,
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        if (c.recording) ...[
                          const _Dot(color: Color(0xFFE9F0F7)),
                          const SizedBox(width: 5),
                          const Text('نهایی',
                              style: TextStyle(
                                  fontSize: 11.5, color: Color(0xFF8C99A8))),
                          const SizedBox(width: 14),
                          const _Dot(color: Color(0xFFF2B45C)),
                          const SizedBox(width: 5),
                          const Text('در حال پردازش',
                              style: TextStyle(
                                  fontSize: 11.5, color: Color(0xFF8C99A8))),
                          const Spacer(),
                        ] else
                          const Spacer(),
                        Text(
                          'متن قابل ویرایش است؛ هر جای آن می‌توانید تایپ کنید.',
                          style: TextStyle(
                              fontSize: 11.5,
                              color: Colors.white.withValues(alpha: 0.45)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                const Icon(Icons.bolt, size: 16, color: Color(0xFF5B6775)),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    Platform.isAndroid
                        ? 'برای دیکته در هر برنامه‌ای، از تنظیمات این برنامه را به‌عنوان کیبورد گوشی فعال کنید و در کیبورد دکمهٔ میکروفون را بزنید.'
                        : Platform.isLinux
                            ? 'میان‌بر Super+Alt+D از صفحهٔ تنظیمات نصب می‌شود. متن در کلیپ‌بورد کپی می‌شود؛ با Ctrl+V در هر برنامه‌ای بچسبانید.'
                            : 'متن پس از توقف به‌طور خودکار در کلیپ‌بورد کپی می‌شود؛ با Ctrl+V در هر برنامه‌ای بچسبانید.',
                    style: TextStyle(
                        fontSize: 12,
                        color: Colors.white.withValues(alpha: 0.45)),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _Dot extends StatelessWidget {
  final Color color;
  const _Dot({required this.color});

  @override
  Widget build(BuildContext context) => Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );
}

class _LivePreviewCard extends StatelessWidget {
  final DictationController controller;
  const _LivePreviewCard({required this.controller});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final s = c.store.settings;
    final live = c.livePreview;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _Dot(
                  color: live.isNotEmpty
                      ? const Color(0xFFF2B45C)
                      : const Color(0xFF8C99A8),
                ),
                const SizedBox(width: 6),
                const Text(
                  'در حال پردازش',
                  style: TextStyle(fontSize: 12, color: Color(0xFF8C99A8)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (live.isEmpty)
              const Text(
                'در حال شنیدن…',
                style: TextStyle(color: Color(0xFF5B6775), fontSize: 14),
              )
            else
              Text(
                live,
                textDirection: TextDirection.rtl,
                textAlign: TextAlign.right,
                style: TextStyle(
                  fontSize: s.fontSize,
                  height: s.lineHeight,
                  color: const Color(0xFFF2B45C),
                  fontFamily: 'Vazirmatn',
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _MicButton extends StatelessWidget {
  final double size;
  final bool recording;
  final bool busy;
  final bool enabled;
  final VoidCallback onTap;
  const _MicButton({
    this.size = 96,
    required this.recording,
    required this.busy,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        boxShadow: [
          BoxShadow(
            color: (recording ? const Color(0xFFFF6B6B) : const Color(0xFF2DD4A7))
                .withValues(alpha: 0.35),
            blurRadius: recording ? 55 : 30,
            spreadRadius: recording ? 14 : 2,
          ),
        ],
      ),
      child: SizedBox(
        width: size,
        height: size,
        child: Material(
          color: Colors.transparent,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: (!enabled || busy) && !recording ? null : onTap,
            child: Ink(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  colors: busy
                      ? [const Color(0xFF334155), const Color(0xFF1E293B)]
                      : recording
                          ? [const Color(0xFFFF7A7A), const Color(0xFFE11D48)]
                          : [const Color(0xFF3EE8B5), const Color(0xFF0EA5E9)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
              ),
              child: busy
                  ? const Center(
                      child: SizedBox(
                        width: 34,
                        height: 34,
                        child: CircularProgressIndicator(
                            strokeWidth: 3, color: Colors.white70),
                      ),
                    )
                  : Icon(
                      recording ? Icons.stop_rounded : Icons.mic_rounded,
                      size: size * 0.4,
                      color: const Color(0xFF06121C),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class ModelsView extends StatefulWidget {
  final DictationController controller;
  const ModelsView({super.key, required this.controller});

  @override
  State<ModelsView> createState() => _ModelsViewState();
}

class _ModelsViewState extends State<ModelsView> {
  final Map<String, double?> _progress = {};
  final Map<String, String> _status = {};
  final Map<String, int> _file = {};
  final Map<String, int> _total = {};
  String? _busy;

  Future<void> _download(Pack pack) async {
    setState(() {
      _busy = pack.id;
      _progress[pack.id] = null;
      _status[pack.id] = 'شروع دانلود…';
      _file[pack.id] = 0;
      _total[pack.id] = 0;
    });
    try {
      await widget.controller.repo.downloadPack(pack, (status, p, file, total) {
        if (!mounted) return;
        setState(() {
          _status[pack.id] = status;
          _progress[pack.id] = p;
          _file[pack.id] = file;
          _total[pack.id] = total;
        });
      });
      if (!mounted) return;
      setState(() {
        _progress.remove(pack.id);
        _file.remove(pack.id);
        _total.remove(pack.id);
        _status[pack.id] = 'نصب شد';
      });
      widget.controller.refresh();
      if (widget.controller.installedPackFor(widget.controller.lang) == null) {
        await widget.controller.setLanguage(pack.languages.first);
      }
      if (mounted) _toast(context, 'بستهٔ ${pack.label} آماده است');
    } catch (e, st) {
      AppLog.e('models', 'download ${pack.id} failed: $e', e, st);
      if (!mounted) return;
      setState(() {
        _progress.remove(pack.id);
        _file.remove(pack.id);
        _total.remove(pack.id);
        _status[pack.id] = 'خطا: ${e.toString().replaceFirst('Exception: ', '')}';
      });
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final installed = controller.repo.installedPacks;
    return ListView(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 28),
      children: [
        const Text('بسته‌های زبان',
            style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
        const SizedBox(height: 6),
        const Text(
          'مدل‌ها از GitHub دانلود می‌شوند (مدل رسمی Telegram Messenger). هر بسته یک بار دانلود می‌شود.',
          style: TextStyle(color: Color(0xFF9AA7B5)),
        ),
        const SizedBox(height: 18),
        if (installed.isNotEmpty)
          Card(
            child: ListTile(
              leading: const Icon(Icons.check_circle, color: Color(0xFF2DD4A7)),
              title: Text('نصب‌شده: ${installed.map((p) => p.label).join('، ')}'),
              subtitle: Text('زبان فعال: ${langLabel(controller.lang)}'),
            ),
          ),
        const SizedBox(height: 10),
        for (final pack in packs)
          _PackTile(
            pack: pack,
            installed: controller.repo.packInstalled(pack),
            active: controller.installedPackFor(controller.lang)?.id == pack.id,
            busy: _busy == pack.id,
            progress: _progress[pack.id],
            file: _file[pack.id],
            total: _total[pack.id],
            status: _status[pack.id],
            onDownload: _busy == null ? () => _download(pack) : null,
            onPickLanguage: controller.repo.packInstalled(pack)
                ? () async {
                    final code = await _pickLanguage(context, pack);
                    if (code != null) await controller.setLanguage(code);
                  }
                : null,
          ),
      ],
    );
  }
}

Future<String?> _pickLanguage(BuildContext context, Pack pack) async {
  if (pack.languages.length <= 1) return pack.languages.first;
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('زبان ${pack.label}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final code in pack.languages)
            ListTile(
              title: Text(langLabel(code)),
              onTap: () => Navigator.pop(context, code),
            ),
        ],
      ),
    ),
  );
}

class _PackTile extends StatelessWidget {
  final Pack pack;
  final bool installed;
  final bool active;
  final bool busy;
  final double? progress;
  final int? file;
  final int? total;
  final String? status;
  final VoidCallback? onDownload;
  final VoidCallback? onPickLanguage;

  const _PackTile({
    required this.pack,
    required this.installed,
    required this.active,
    required this.busy,
    required this.progress,
    required this.file,
    required this.total,
    required this.status,
    required this.onDownload,
    required this.onPickLanguage,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
        child: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: const Color(0xFF0E131A),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(
                installed ? Icons.verified : Icons.language,
                color: installed ? const Color(0xFF2DD4A7) : const Color(0xFF6E7C8C),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(pack.label,
                          style: const TextStyle(
                              fontSize: 16, fontWeight: FontWeight.w700)),
                      if (active) ...[
                        const SizedBox(width: 8),
                        const _Chip(
                            icon: Icons.bolt,
                            text: 'فعال',
                            color: Color(0xFF2DD4A7)),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '${pack.languages.map(langLabel).join('، ')} • ${pack.mb.toStringAsFixed(1)} مگابایت',
                    style: const TextStyle(
                        fontSize: 12.5, color: Color(0xFF8C99A8)),
                  ),
                  if (status != null) ...[
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        if (busy && total != null && total! > 1) ...[
                          _Chip(
                            icon: Icons.layers_outlined,
                            text: 'فایل ${file ?? 0} از $total',
                            color: const Color(0xFF2DD4A7),
                          ),
                          const SizedBox(width: 8),
                        ],
                        Expanded(
                          child: Text(
                            status!.startsWith('خطا') || !busy
                                ? status!
                                : 'دریافت $status',
                            style: TextStyle(
                                fontSize: 12,
                                color: status!.startsWith('خطا')
                                    ? const Color(0xFFFF8A8A)
                                    : const Color(0xFF8C99A8)),
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (progress != null) ...[
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: LinearProgressIndicator(
                        value: total != null && total! > 1
                            ? ((file ?? 1) - 1 + progress!) / total!
                            : progress,
                        minHeight: 6,
                        backgroundColor: const Color(0xFF0E131A),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            if (installed)
              OutlinedButton(
                onPressed: onPickLanguage,
                child: Text(active ? 'انتخاب زبان' : 'استفاده'),
              )
            else
              FilledButton.icon(
                onPressed: busy ? null : onDownload,
                icon: busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.download, size: 18),
                label: const Text('دانلود'),
              ),
          ],
        ),
      ),
    );
  }
}

class HistoryView extends StatelessWidget {
  final DictationController controller;
  final VoidCallback onEdit;
  const HistoryView(
      {super.key, required this.controller, required this.onEdit});

  @override
  Widget build(BuildContext context) {
    final store = controller.store;
    return ListView(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 28),
      children: [
        Row(
          children: [
            const Expanded(
              child: Text('تاریخچه',
                  style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
            ),
            if (store.history.isNotEmpty)
              TextButton.icon(
                onPressed: () {
                  store.clearHistory();
                  controller.refresh();
                },
                icon: const Icon(Icons.delete_sweep_outlined),
                label: const Text('پاک کردن همه'),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (store.history.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 60),
            child: Center(
              child: Text('هنوز متنی ثبت نشده است.',
                  style: TextStyle(color: Color(0xFF7C8998))),
            ),
          ),
        for (final item in store.history)
          Card(
            margin: const EdgeInsets.only(bottom: 10),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SelectableText(item.text,
                            style: const TextStyle(fontSize: 15, height: 1.8)),
                        const SizedBox(height: 6),
                        Text(_fmtDate(item.at),
                            style: const TextStyle(
                                fontSize: 11.5, color: Color(0xFF6E7C8C))),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'کپی',
                    icon: const Icon(Icons.copy_outlined, size: 20),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: item.text));
                      _toast(context, 'متن کپی شد');
                    },
                  ),
                  IconButton(
                    tooltip: 'ویرایش',
                    icon: const Icon(Icons.edit_outlined, size: 20),
                    onPressed: () {
                      store.removeHistory(item);
                      controller.loadText(item.text);
                      onEdit();
                    },
                  ),
                  IconButton(
                    tooltip: 'حذف',
                    icon: const Icon(Icons.delete_outline, size: 20),
                    onPressed: () => controller.removeHistoryItem(item),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

const MethodChannel _androidChannel = MethodChannel('system_dictation/android');

class AndroidKeyboardCard extends StatefulWidget {
  const AndroidKeyboardCard({super.key});

  @override
  State<AndroidKeyboardCard> createState() => _AndroidKeyboardCardState();
}

class _AndroidKeyboardCardState extends State<AndroidKeyboardCard> {
  bool? _enabled;
  bool? _selected;
  bool? _mic;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final s = await _androidChannel
          .invokeMapMethod<String, dynamic>('keyboardStatus');
      if (!mounted) return;
      setState(() {
        _enabled = s?['enabled'] as bool?;
        _selected = s?['selected'] as bool?;
        _mic = s?['hasMic'] as bool?;
      });
    } catch (e, st) {
      AppLog.w('ime', 'keyboardStatus failed: $e', e, st);
    }
  }

  Future<void> _invoke(String method, String message) async {
    try {
      await _androidChannel.invokeMethod<void>(method);
      if (!mounted) return;
      _toast(context, message);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await _refresh();
    } catch (e, st) {
      AppLog.w('ime', '$method failed: $e', e, st);
      if (mounted) _toast(context, 'انجام نشد: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.keyboard_alt_outlined, color: Color(0xFF2DD4A7)),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text('کیبورد آفلاین اندروید',
                      style:
                          TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                ),
                IconButton(
                  tooltip: 'بررسی دوباره',
                  icon: const Icon(Icons.refresh, size: 20),
                  onPressed: _refresh,
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'این برنامه می‌تواند به‌عنوان کیبورد گوشی انتخاب شود. بعد از فعال‌سازی، در هر برنامه‌ای کیبورد «دیکته» را انتخاب کنید و دکمهٔ میکروفون را بزنید. متن در همان کادر ورودی نوشته می‌شود.',
              style: TextStyle(color: Color(0xFF9AA7B5), height: 1.8),
            ),
            const SizedBox(height: 12),
            _imeStatus(_enabled, 'کیبورد در تنظیمات فعال است', 'کیبورد هنوز فعال نشده'),
            const SizedBox(height: 6),
            _imeStatus(_selected, 'کیبورد فعلی: دیکته', 'کیبورد «دیکته» انتخاب نشده'),
            const SizedBox(height: 6),
            _imeStatus(_mic, 'اجازهٔ میکروفون داده شده', 'اجازهٔ میکروفون داده نشده'),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: () => _invoke('openKeyboardSettings',
                      'در تنظیمات، کیبورد «دیکته» را فعال کنید'),
                  icon: const Icon(Icons.settings_suggest_outlined, size: 18),
                  label: const Text('فعال‌سازی کیبورد'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _invoke(
                      'showKeyboardPicker', 'کیبورد «دیکته» را انتخاب کنید'),
                  icon: const Icon(Icons.swap_horiz, size: 18),
                  label: const Text('انتخاب کیبورد'),
                ),
                OutlinedButton.icon(
                  onPressed: () =>
                      _invoke('requestMic', 'اجازهٔ میکروفون را تأیید کنید'),
                  icon: const Icon(Icons.mic_none, size: 18),
                  label: const Text('اجازهٔ میکروفون'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _imeStatus(bool? value, String yes, String no) {
    final color = value == null
        ? const Color(0xFF8C99A8)
        : value
            ? const Color(0xFF2DD4A7)
            : const Color(0xFFFFB86B);
    return Row(
      children: [
        _Dot(color: color),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            value == null ? 'در حال بررسی…' : (value ? yes : no),
            style: TextStyle(fontSize: 12.5, color: color),
          ),
        ),
      ],
    );
  }
}

class AboutView extends StatelessWidget {
  final DictationController controller;
  const AboutView({super.key, required this.controller});

  Future<void> _open(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 28),
      children: [
        const Text('درباره',
            style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
        const SizedBox(height: 18),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'این نرم‌افزار توسط صالح موحدی فعال حوزه نرم‌افزار و با الهام از موتور پردازش صوت به متن ارائه شده توسط تیم تلگرام ساخته شده است.',
                  style: TextStyle(height: 1.9, fontSize: 14),
                  textAlign: TextAlign.right,
                ),
                const SizedBox(height: 18),
                const Text('راه‌های ارتباطی',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                const SizedBox(height: 10),
                _ContactTile(
                  icon: Icons.telegram,
                  label: 'تلگرام',
                  url: 'https://t.me/smvhd',
                  onTap: _open,
                ),
                _ContactTile(
                  icon: Icons.chat,
                  label: 'پیام‌رسان بله',
                  url: 'https://ble.ir/smvhd',
                  onTap: _open,
                ),
                _ContactTile(
                  icon: Icons.phone,
                  label: 'واتساپ',
                  url: 'https://wa.me/saleh.movahedi',
                  onTap: _open,
                ),
                _ContactTile(
                  icon: Icons.system_update_alt,
                  label: 'آخرین نسخه (GitHub Releases)',
                  url: 'https://github.com/saleh-movahedi/android-dictation/releases/latest',
                  onTap: _open,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ContactTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final String url;
  final Future<void> Function(String) onTap;
  const _ContactTile({
    required this.icon,
    required this.label,
    required this.url,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(icon, color: const Color(0xFF2DD4A7)),
      title: Text(label),
      subtitle: Text(url,
          style: const TextStyle(fontSize: 12, color: Color(0xFF8C99A8))),
      trailing: const Icon(Icons.open_in_new, size: 18),
      onTap: () => onTap(url),
    );
  }
}

class SettingsView extends StatefulWidget {
  final DictationController controller;
  const SettingsView({super.key, required this.controller});

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  DictationController get controller => widget.controller;

  @override
  Widget build(BuildContext context) {
    final store = controller.store;
    final installed = controller.repo.installedPacks;
    final langs = <String>{
      for (final p in installed) ...p.languages,
    }.toList();
    return ListView(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 28),
      children: [
        const Text('تنظیمات',
            style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
        const SizedBox(height: 18),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.translate),
                title: const Text('زبان دیکته'),
                subtitle: Text(langs.isEmpty
                    ? 'هیچ بسته‌ای نصب نیست'
                    : langLabel(controller.lang)),
                trailing: DropdownButton<String>(
                  value: langs.contains(controller.lang) ? controller.lang : null,
                  hint: const Text('انتخاب'),
                  items: [
                    for (final code in langs)
                      DropdownMenuItem(value: code, child: Text(langLabel(code))),
                  ],
                  onChanged: langs.isEmpty
                      ? null
                      : (v) {
                          if (v != null) controller.setLanguage(v);
                        },
                ),
              ),
              const Divider(height: 1),
              SwitchListTile(
                secondary: const Icon(Icons.content_paste_go),
                title: const Text('کپی خودکار متن'),
                subtitle: const Text('متن پایانی خودکار در کلیپ‌بورد کپی شود'),
                value: store.settings.autoCopy,
                onChanged: (v) {
                  store.settings.autoCopy = v;
                  store.saveSettings();
                  controller.refresh();
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('ظاهر و اندازه‌ها',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                const SizedBox(height: 10),
                _slider('اندازهٔ متن', store.settings.fontSize, 14, 26, (v) {
                  store.settings.fontSize = v;
                  store.saveSettings();
                  controller.refresh();
                  setState(() {});
                }),
                _slider('فاصلهٔ خطوط', store.settings.lineHeight, 1.2, 2.4, (v) {
                  store.settings.lineHeight = v;
                  store.saveSettings();
                  controller.refresh();
                  setState(() {});
                }),
                _slider('حاشیهٔ باکس متن', store.settings.boxPadding, 4, 24, (v) {
                  store.settings.boxPadding = v;
                  store.saveSettings();
                  controller.refresh();
                  setState(() {});
                }),
                _slider('اندازهٔ دکمهٔ میکروفون', store.settings.micSize, 64, 160, (v) {
                  store.settings.micSize = v;
                  store.saveSettings();
                  controller.refresh();
                  setState(() {});
                }),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    Icon(Icons.bug_report_outlined, color: Color(0xFFF2B45C)),
                    SizedBox(width: 10),
                    Text('گزارش برنامه (لاگ)',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w700)),
                  ],
                ),
                const SizedBox(height: 10),
                const Text(
                  'خطاها و رویدادهای مهم در یک فایل متنی ذخیره می‌شوند. برای بررسی مشکل، متن آن را کپی کنید و بفرستید.',
                  style: TextStyle(color: Color(0xFF9AA7B5), height: 1.8),
                ),
                const SizedBox(height: 10),
                SelectableText(AppLog.filePath,
                    style: const TextStyle(fontSize: 12.5)),
                const SizedBox(height: 12),
                Row(
                  children: [
                    FilledButton.icon(
                      onPressed: () {
                        final log = AppLog.read();
                        Clipboard.setData(ClipboardData(
                            text: log.isEmpty ? '(لاگ خالی است)' : log));
                        _toast(context, 'گزارش کپی شد');
                      },
                      icon: const Icon(Icons.copy_all_outlined),
                      label: const Text('کپی گزارش'),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton.icon(
                      onPressed: () {
                        AppLog.clear();
                        _toast(context, 'گزارش پاک شد');
                      },
                      icon: const Icon(Icons.delete_outline),
                      label: const Text('پاک کردن'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        if (Platform.isAndroid)
          const AndroidKeyboardCard()
        else if (Platform.isLinux)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.keyboard_command_key, color: Color(0xFF2DD4A7)),
                      SizedBox(width: 10),
                      Text('میان‌بر صفحه‌کلید',
                          style: TextStyle(
                              fontSize: 16, fontWeight: FontWeight.w700)),
                    ],
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'با نصب میان‌بر، در هر برنامه‌ای Super+Alt+D را بزنید. ضبط شروع می‌شود؛ دوباره بزنید تا تمام شود. متن در کلیپ‌بورد کپی می‌شود و یک اعلان می‌آید.',
                    style: TextStyle(color: Color(0xFF9AA7B5), height: 1.8),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(
                    onPressed: () async {
                      final ok = await _installShortcut();
                      if (!context.mounted) return;
                      _toast(context,
                          ok ? 'میان‌بر نصب شد: Super+Alt+D' : 'نصب میان‌بر ناموفق بود');
                    },
                    icon: const Icon(Icons.add_link),
                    label: const Text('نصب میان‌بر روی GNOME'),
                  ),
                ],
              ),
            ),
          ),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('مسیرها',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                const SizedBox(height: 10),
                _kv('پوشهٔ مدل‌ها', modelsDirPath()),
                _kv('پوشهٔ داده', dataDirPath()),
                _kv('کتابخانه', findLibrary()),
                _kv('نسخه', '$appVersion (build $appBuild)'),
                const SizedBox(height: 6),
                const Text(
                  'همه‌چیز روی همین دستگاه اجرا می‌شود. هیچ صدایی به اینترنت فرستاده نمی‌شود.',
                  style: TextStyle(color: Color(0xFF9AA7B5)),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  static Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
                width: 110,
                child: Text(k, style: const TextStyle(color: Color(0xFF8C99A8)))),
            Expanded(
              child: SelectableText(v,
                  style: const TextStyle(fontSize: 12.5, height: 1.5)),
            ),
          ],
        ),
      );
}

Future<bool> _installShortcut() async {
  const base = 'org.gnome.settings-daemon.plugins.media-keys';
  const path =
      '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/system-dictation/';
  final cli = findCliPath();
  try {
    final r = await Process.run('gsettings', ['get', base, 'custom-keybindings']);
    final current = r.stdout.toString();
    final entries = RegExp(r"'(/[^']*)'")
        .allMatches(current)
        .map((m) => m.group(1)!)
        .toList();
    if (!entries.contains(path)) entries.add(path);
    final arr = '[${entries.map((e) => "'$e'").join(', ')}]';
    await Process.run('gsettings', ['set', base, 'custom-keybindings', arr]);
    final schema =
        'org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:$path';
    await Process.run('gsettings', ['set', schema, 'name', 'دیکته']);
    await Process.run('gsettings', ['set', schema, 'command', '$cli toggle']);
    await Process.run('gsettings', ['set', schema, 'binding', '<Super><Alt>d']);
    return true;
  } catch (_) {
    return false;
  }
}

class _Chip extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color color;
  const _Chip({required this.icon, required this.text, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(30),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 5),
          Text(text,
              style: TextStyle(
                  fontSize: 12, color: color, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

class _ErrorCard extends StatelessWidget {
  final String text;
  const _ErrorCard({required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0x33FF6B6B),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0x66FF6B6B)),
      ),
      child: Row(
        children: [
          const Icon(Icons.error_outline, color: Color(0xFFFF9B9B)),
          const SizedBox(width: 10),
          Expanded(
              child: Text(text,
                  style: const TextStyle(color: Color(0xFFFFC9C9)))),
        ],
      ),
    );
  }
}

Widget _slider(String label, double value, double min, double max,
    ValueChanged<double> onChanged) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      children: [
        SizedBox(width: 150, child: Text(label)),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: ((max - min) * 2).round(),
            label: value.toStringAsFixed(1),
            onChanged: onChanged,
          ),
        ),
        SizedBox(width: 44, child: Text(value.toStringAsFixed(1))),
      ],
    ),
  );
}

void _toast(BuildContext context, String text) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
}

String _fmtDate(DateTime d) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(d.hour)}:${two(d.minute)} • ${two(d.year)}/${two(d.month)}/${two(d.day)}';
}
