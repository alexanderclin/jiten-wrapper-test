import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

const MethodChannel _audio = MethodChannel('jiten/audio');
const String _site = 'https://jiten.moe';
const int _maxClipBytes = 5 * 1024 * 1024; // Jiten's card upload limit.

const Color _initialTopColor = Color(0xFF312E81);

SystemUiOverlayStyle _systemBarStyle(Color top) {
  final useDarkIcons = top.computeLuminance() >= 0.179;
  return SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: useDarkIcons ? Brightness.dark : Brightness.light,
    statusBarBrightness: useDarkIcons ? Brightness.light : Brightness.dark,
    systemNavigationBarColor: Colors.transparent,
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(_systemBarStyle(_initialTopColor));
  final bridge = await rootBundle.loadString('assets/jiten_audio.js');
  final safeAreaScript =
      await rootBundle.loadString('assets/jiten_safe_area.js');
  final opusLoader =
      await rootBundle.loadString('assets/opus/opus-stream-decoder.js');
  final opusBinary =
      await rootBundle.load('assets/opus/opus-stream-decoder.wasm');
  final wasm = base64Encode(opusBinary.buffer.asUint8List(
    opusBinary.offsetInBytes,
    opusBinary.lengthInBytes,
  ));
  runApp(JitenWrapperApp(safeAreaScript: safeAreaScript, audioScript: '''
(function () {
  if (location.origin !== '$_site') return;
  let opusDecoder;
  window.__jitenOpusDecoder = () => opusDecoder ??= (function () {
    var Module = { wasmBinary: Uint8Array.from(atob('$wasm'), (c) => c.charCodeAt(0)) };
    const exports = undefined;
    $opusLoader
    return Module.OpusStreamDecoder;
  })();
  $bridge
})();
'''));
}

class JitenWrapperApp extends StatefulWidget {
  const JitenWrapperApp({
    required this.audioScript,
    required this.safeAreaScript,
    super.key,
  });

  final String audioScript;
  final String safeAreaScript;

  @override
  State<JitenWrapperApp> createState() => _JitenWrapperAppState();
}

class _JitenWrapperAppState extends State<JitenWrapperApp>
    with WidgetsBindingObserver {
  CreateWindowAction? _popupAction;
  InAppWebViewController? _webViewController;
  String? _requestedId;
  HttpClient? _download;
  bool _isJitenPage = true;
  final _pageColors = ValueNotifier<({Color top, Color bottom})?>(null);
  Color? _overhangColor = _initialTopColor;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _audio.setMethodCallHandler(_nativeEvent);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _audio.setMethodCallHandler(null);
    _pageColors.dispose();
    unawaited(_stopAudio());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      final id = _requestedId;
      unawaited(_stopAudio());
      if (id != null) unawaited(_notifyPage(id, 'stopped'));
    }
  }

  @override
  void didChangeMetrics() {
    unawaited(_refreshPageInsets());
  }

  Future<void> _refreshPageInsets() async {
    if (!_isJitenPage) return;
    try {
      await _webViewController?.evaluateJavascript(
        source: 'void window.__jitenRefreshInsets?.()',
        contentWorld: ContentWorld.PAGE,
      );
    } on PlatformException {
      // The web content process may have closed.
    }
  }

  Future<void> _nativeEvent(MethodCall event) async {
    if (event.method != 'finished') return;
    final args = Map<String, dynamic>.from(event.arguments as Map);
    final id = args['id'] as String;
    if (id != _requestedId) return;
    _requestedId = null;
    await _notifyPage(id, args['outcome'] as String);
  }

  Future<void> _notifyPage(String id, String outcome) async {
    try {
      await _webViewController?.evaluateJavascript(
        source:
            'window.__jitenAudioFinished?.(${jsonEncode(id)}, ${jsonEncode(outcome)})',
        contentWorld: ContentWorld.PAGE,
      );
    } on PlatformException {
      // The web content process may have closed.
    }
  }

  Future<void> _stopAudio({String? id}) async {
    final requested = _requestedId;
    if (requested == null || (id != null && requested != id)) return;
    _requestedId = null;
    _download?.close(force: true);
    _download = null;
    try {
      await _audio.invokeMethod<void>('stop', {'id': requested});
    } on PlatformException {
      // The player may have closed with the view.
    }
  }

  // Same-origin requests use WebKit's session. Only public Jiten/CDN URLs
  // can use the cookie-free downloader when the media CDN blocks CORS.
  Future<String?> _downloadClip(Uri url, HttpClient client) async {
    final trustedHost = url.host == 'jiten.moe' ||
        url.host.endsWith('.jiten.moe') ||
        (url.host.endsWith('.b-cdn.net') &&
            url.path.startsWith('/card-media/'));
    if (url.scheme != 'https' || url.port != 443 || !trustedHost) return null;
    const timeout = Duration(seconds: 12);
    final request = await client.getUrl(url).timeout(timeout);
    request.followRedirects = false;
    final response = await request.close().timeout(timeout);
    if (response.statusCode != HttpStatus.ok ||
        response.contentLength > _maxClipBytes) {
      return null;
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(timeout)) {
      if (bytes.length + chunk.length > _maxClipBytes) return null;
      bytes.add(chunk);
    }
    return bytes.isEmpty ? null : base64Encode(bytes.takeBytes());
  }

  Future<dynamic> _handleAudio(List<dynamic> messages) async {
    if (!_isJitenPage || messages.isEmpty || messages.first is! Map) {
      return null;
    }
    final args = Map<String, dynamic>.from(messages.first as Map);
    final id = args['id'];
    final method = args['method'];
    if (id is! String || id.length > 80) return null;
    if (method == 'stop') {
      await _stopAudio(id: id);
      return null;
    }

    try {
      switch (method) {
        case 'download':
          final clip = Uri.tryParse(args['url'] as String? ?? '');
          if (clip == null) return null;
          _requestedId = id;
          _download?.close(force: true);
          final client = HttpClient();
          _download = client;
          try {
            final base64 = await _downloadClip(clip, client);
            return id == _requestedId ? base64 : null;
          } finally {
            client.close(force: true);
            if (identical(_download, client)) _download = null;
          }
        case 'play':
          final base64 = args.remove('base64');
          if (base64 is! String ||
              base64.length > ((_maxClipBytes + 2) ~/ 3) * 4) {
            return false;
          }
          final bytes = base64Decode(base64);
          if (bytes.isEmpty || bytes.length > _maxClipBytes) return false;
          args['bytes'] = bytes;
          _requestedId = id;
          return await _audio.invokeMethod<bool>('play', args) ?? false;
        case 'speak':
          _requestedId = id;
          return await _audio.invokeMethod<bool>('speak', args) ?? false;
        case 'volume':
          if (_requestedId == id) {
            await _audio.invokeMethod<void>('volume', args);
          }
          return null;
        default:
          return null;
      }
    } catch (_) {
      return null;
    }
  }

  void _closePopup() {
    if (!mounted || _popupAction == null) {
      return;
    }
    setState(() {
      _popupAction = null;
    });
  }

  bool _handlePageColors(List<dynamic> args) {
    if (!mounted || !_isJitenPage || args.length != 3) return false;
    final top = args[0];
    final bottom = args[1];
    if (top is! int ||
        bottom is! int ||
        top < 0 ||
        top > 0xFFFFFF ||
        bottom < 0 ||
        bottom > 0xFFFFFF) {
      return false;
    }
    _pageColors.value = (
      top: Color(0xFF000000 | top),
      bottom: Color(0xFF000000 | bottom),
    );
    final overhang = args[2];
    if (overhang is int && overhang >= 0 && overhang <= 0xFFFFFF) {
      unawaited(_setOverhangColor(Color(0xFF000000 | overhang)));
    }
    return true;
  }

  Future<void> _setOverhangColor(Color color) async {
    final controller = _webViewController;
    if (controller == null || _overhangColor == color) return;
    _overhangColor = color;
    try {
      await controller.setSettings(
          settings: _mainSettings(overhangColor: color));
    } on PlatformException {
      if (_overhangColor == color) _overhangColor = null;
    }
  }

  Map<String, double>? _handleViewportInsets(List<dynamic> args) {
    if (!mounted || !_isJitenPage) return null;
    final view = View.of(context);
    return {
      'top': view.padding.top / view.devicePixelRatio,
      'bottom': view.padding.bottom / view.devicePixelRatio,
    };
  }

  InAppWebViewSettings _mainSettings({Color overhangColor = _initialTopColor}) {
    return InAppWebViewSettings(
      javaScriptEnabled: true,
      mediaPlaybackRequiresUserGesture: false,
      allowsInlineMediaPlayback: true,
      allowsBackForwardNavigationGestures: true,
      contentInsetAdjustmentBehavior:
          ScrollViewContentInsetAdjustmentBehavior.NEVER,
      underPageBackgroundColor: overhangColor,
      useShouldOverrideUrlLoading: true,
      // Google Identity Services opens its account picker / consent
      // flow with window.open(). Without these, the popup request is
      // ignored and sign-in stalls on a white page.
      supportMultipleWindows: true,
      javaScriptCanOpenWindowsAutomatically: true,
    );
  }

  InAppWebViewSettings _popupSettings() {
    // Same as the main WebView, except nested popups are disabled:
    // the popup itself must not open further windows.
    return InAppWebViewSettings(
      javaScriptEnabled: true,
      mediaPlaybackRequiresUserGesture: false,
      allowsInlineMediaPlayback: true,
      allowsBackForwardNavigationGestures: true,
      useShouldOverrideUrlLoading: true,
      supportMultipleWindows: false,
      javaScriptCanOpenWindowsAutomatically: false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final CreateWindowAction? popupAction = _popupAction;
    return MaterialApp(
      title: 'Jiten',
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        extendBody: true,
        body: Stack(
          children: [
            Positioned.fill(
              child: ValueListenableBuilder(
                valueListenable: _pageColors,
                builder: (context, colors, child) {
                  final top = colors?.top ?? _initialTopColor;
                  final bottom = colors?.bottom ??
                      (MediaQuery.platformBrightnessOf(context) ==
                              Brightness.dark
                          ? Colors.black
                          : const Color(0xFFFAFAFA));
                  return AnnotatedRegion<SystemUiOverlayStyle>(
                    value: _systemBarStyle(top),
                    child: ColoredBox(
                      color: bottom,
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: Container(
                          color: top,
                          width: double.infinity,
                          height: MediaQuery.paddingOf(context).top,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            SafeArea(
              top: !_isJitenPage,
              bottom: !_isJitenPage,
              child: InAppWebView(
                initialUrlRequest: URLRequest(
                  url: WebUri('https://jiten.moe/'),
                ),
                initialSettings: _mainSettings(),
                // Native audio bridge injection, main WebView only.
                // Not added to the Google popup WebView.
                initialUserScripts: UnmodifiableListView<UserScript>([
                  UserScript(
                    source: widget.audioScript,
                    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                    forMainFrameOnly: true,
                    // Explicit: the bridge patches page prototypes and
                    // defines window.__jitenNativeAudioDone in the
                    // page's own JS world.
                    contentWorld: ContentWorld.PAGE,
                  ),
                  UserScript(
                    source: widget.safeAreaScript,
                    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_END,
                    forMainFrameOnly: true,
                    contentWorld: ContentWorld.PAGE,
                  ),
                ]),
                onWebViewCreated: (controller) {
                  _webViewController = controller;
                  controller.addJavaScriptHandler(
                    handlerName: 'jitenAudio',
                    callback: _handleAudio,
                  );
                  controller.addJavaScriptHandler(
                    handlerName: 'jitenSafeArea',
                    callback: _handlePageColors,
                  );
                  controller.addJavaScriptHandler(
                    handlerName: 'jitenViewportInsets',
                    callback: _handleViewportInsets,
                  );
                },
                onLoadStart: (controller, url) {
                  final isJiten =
                      url?.scheme == 'https' && url?.origin == _site;
                  if (mounted && isJiten != _isJitenPage) {
                    setState(() => _isJitenPage = isJiten);
                  }
                  unawaited(_stopAudio());
                },
                onLoadStop: (controller, url) => _refreshPageInsets(),
                onWebContentProcessDidTerminate: (_) {
                  if (mounted) {
                    setState(() => _isJitenPage = false);
                    _pageColors.value = null;
                    _overhangColor = null;
                  }
                  unawaited(_stopAudio());
                },
                shouldOverrideUrlLoading: (controller, navigationAction) async {
                  // Keep all navigation inside the WebView so Jiten login
                  // and in-site links keep working.
                  return NavigationActionPolicy.ALLOW;
                },
                onCreateWindow: (controller, createWindowAction) async {
                  // Claim the popup and show it as a full-screen overlay
                  // backed by a second WebView bound to this windowId.
                  // The windowId (not the URL) preserves the JavaScript
                  // window.opener link, so the popup can report the
                  // Google credential back to the main page.
                  if (!mounted) {
                    return false;
                  }
                  setState(() {
                    _popupAction = createWindowAction;
                  });
                  return true;
                },
                onCloseWindow: (controller) {
                  _closePopup();
                },
              ),
            ),
            if (popupAction != null)
              Positioned.fill(
                child: Scaffold(
                  extendBody: true,
                  appBar: AppBar(
                    title: const Text('Sign in'),
                    leading: IconButton(
                      icon: const Icon(Icons.close),
                      tooltip: 'Close',
                      onPressed: _closePopup,
                    ),
                  ),
                  // No SafeArea: the popup WebView extends to the
                  // bottom screen edge (no bottom bar).
                  body: InAppWebView(
                    // A distinct key per windowId: a fresh popup must
                    // get a fresh native WebView bound to its windowId.
                    key: ValueKey('popup-${popupAction.windowId}'),
                    windowId: popupAction.windowId,
                    initialSettings: _popupSettings(),
                    shouldOverrideUrlLoading:
                        (controller, navigationAction) async {
                      return NavigationActionPolicy.ALLOW;
                    },
                    onCloseWindow: (controller) {
                      // window.close() from the popup page (e.g. after
                      // a successful Google sign-in) dismisses it.
                      _closePopup();
                    },
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
