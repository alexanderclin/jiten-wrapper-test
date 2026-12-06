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

/// Light-content status bar (white icons) for the black top bar, shared
/// by the one-time main() call and the AnnotatedRegion in the widget
/// tree (which re-applies it on rebuilds).
const SystemUiOverlayStyle _lightStatusBarStyle = SystemUiOverlayStyle(
  statusBarColor: Colors.transparent,
  statusBarIconBrightness: Brightness.light,
  statusBarBrightness: Brightness.dark,
  systemNavigationBarColor: Colors.transparent,
);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(_lightStatusBarStyle);
  final bridge = await rootBundle.loadString('assets/jiten_audio.js');
  final opusLoader =
      await rootBundle.loadString('assets/opus/opus-stream-decoder.js');
  final opusBinary =
      await rootBundle.load('assets/opus/opus-stream-decoder.wasm');
  final wasm = base64Encode(opusBinary.buffer.asUint8List(
    opusBinary.offsetInBytes,
    opusBinary.lengthInBytes,
  ));
  runApp(JitenWrapperApp(audioScript: '''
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
  const JitenWrapperApp({required this.audioScript, super.key});

  final String audioScript;

  @override
  State<JitenWrapperApp> createState() => _JitenWrapperAppState();
}

class _JitenWrapperAppState extends State<JitenWrapperApp>
    with WidgetsBindingObserver {
  CreateWindowAction? _popupAction;
  InAppWebViewController? _webViewController;
  String? _requestedId;
  HttpClient? _download;
  bool _isJitenPage = false;
  final List<String> _diagEvents = [];

  void _addDiag(String message) {
    if (!mounted) return;
    setState(() {
      _diagEvents.add(message);
      if (_diagEvents.length > 3) _diagEvents.removeAt(0);
    });
  }

  String get _diagText => _diagEvents.isEmpty
      ? 'Audio waiting for a clip…'
      : _diagEvents.join('\n');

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

  Future<void> _nativeEvent(MethodCall event) async {
    if (event.method != 'finished') return;
    final args = Map<String, dynamic>.from(event.arguments as Map);
    final id = args['id'] as String;
    if (id != _requestedId) return;
    _requestedId = null;
    final outcome = args['outcome'] as String;
    _addDiag(
      outcome == 'ended' ? 'Native audio finished' : 'Native audio interrupted',
    );
    await _notifyPage(id, outcome);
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
    if (method == 'stop' || method == 'failed') {
      await _stopAudio(id: id);
      if (method == 'failed') _addDiag('Clip failed to play');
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
          final started =
              await _audio.invokeMethod<bool>('play', args) ?? false;
          _addDiag(
            started ? 'Native clip started' : 'Trying offline audio decoding',
          );
          return started;
        case 'speak':
          _requestedId = id;
          final started =
              await _audio.invokeMethod<bool>('speak', args) ?? false;
          _addDiag(
            started
                ? 'Native system voice started'
                : 'Native system voice failed',
          );
          return started;
        case 'volume':
          if (_requestedId == id) {
            await _audio.invokeMethod<void>('volume', args);
          }
          return null;
        default:
          return null;
      }
    } catch (_) {
      if (id == _requestedId) _addDiag('Native audio request failed');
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

  InAppWebViewSettings _mainSettings() {
    return InAppWebViewSettings(
      javaScriptEnabled: true,
      mediaPlaybackRequiresUserGesture: false,
      allowsInlineMediaPlayback: true,
      allowsBackForwardNavigationGestures: true,
      useShouldOverrideUrlLoading: true,
      // Color shown behind the page when scrolling past its bounds
      // (overscroll bounce) and during load: black, matching the
      // top bar. No site-color matching.
      underPageBackgroundColor: const Color(0xFF000000),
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
      title: 'Jiten Test',
      debugShowCheckedModeBanner: false,
      home: AnnotatedRegion<SystemUiOverlayStyle>(
        // Own the light status-bar style in the widget tree so it is
        // re-applied on rebuilds, not only once in main().
        value: _lightStatusBarStyle,
        child: Scaffold(
          // Solid black: visible in the top and bottom safe-area
          // insets (the black bars) and while the page loads. No white,
          // no site color.
          backgroundColor: const Color(0xFF000000),
          extendBody: true,
          body: Stack(
            children: [
              SafeArea(
                top: true,
                bottom: true,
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
                  ]),
                  onWebViewCreated: (controller) {
                    _webViewController = controller;
                    controller.addJavaScriptHandler(
                      handlerName: 'jitenAudio',
                      callback: _handleAudio,
                    );
                  },
                  onLoadStart: (controller, url) {
                    _isJitenPage =
                        url?.scheme == 'https' && url?.origin == _site;
                    unawaited(_stopAudio());
                  },
                  onWebContentProcessDidTerminate: (_) {
                    _isJitenPage = false;
                    unawaited(_stopAudio());
                  },
                  shouldOverrideUrlLoading:
                      (controller, navigationAction) async {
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
              // Diagnostic readout (v0.1.5 only): thin strip in the
              // bottom black-bar area, newest of the last 3 events.
              // IgnorePointer so it never intercepts review taps.
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: IgnorePointer(
                  child: Container(
                    color: const Color(0xCC000000),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    child: Text(
                      _diagText,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 10,
                        height: 1.3,
                      ),
                    ),
                  ),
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
      ),
    );
  }
}
