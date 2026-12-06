import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:audio_session/audio_session.dart';
// audioplayers re-exports AVAudioSessionCategory (from
// audioplayers_platform_interface), which collides with the same
// name from audio_session used in configureAudioSession() below.
// Hide it: this file only needs audioplayers' player/context APIs,
// never its AVAudioSessionCategory enum.
import 'package:audioplayers/audioplayers.dart'
    hide AVAudioSessionCategory;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Configure the iOS audio session so native playback mixes with other
/// apps' audio instead of interrupting or ducking it.
///
/// Playback category keeps Jiten audio audible with the silent switch
/// on; mixWithOthers lets music / PiP keep playing at full volume
/// underneath it. Deliberately NO duckOthers: that option is what
/// lowers other apps' volume while this session is active.
/// Failures are swallowed: audio setup must never block the WebView.
Future<void> configureAudioSession() async {
  try {
    final AudioSession session = await AudioSession.instance;
    await session.configure(
      const AudioSessionConfiguration(
        avAudioSessionCategory: AVAudioSessionCategory.playback,
        avAudioSessionCategoryOptions:
            AVAudioSessionCategoryOptions.mixWithOthers,
        avAudioSessionMode: AVAudioSessionMode.defaultMode,
        avAudioSessionRouteSharingPolicy:
            AVAudioSessionRouteSharingPolicy.defaultPolicy,
        avAudioSessionSetActiveOptions: AVAudioSessionSetActiveOptions.none,
      ),
    );
    await session.setActive(true);
  } catch (_) {
    // Audio session setup is best-effort for this test build.
  }
}

/// Injected into the main WebView at document start (main frame only).
///
/// Two jobs:
/// 1. Set the page audio session to 'playback' (re-asserted on
///    pageshow / visibilitychange / onLoadStop). With the bridge
///    below intercepting <audio> playback, no element actually plays
///    through WebKit, so this type does not pause or duck other
///    audio; it only matters for the fallback path (a clip that
///    could not be bridged plays through the element) and for any
///    Web Audio the page uses — in both cases the clip stays audible
///    with the silent switch on. 'ambient' was tried in v0.1.2 and
///    is muted by the silent switch, so it is not used here.
/// 2. Patch HTMLAudioElement.prototype.play/pause so Jiten's clips
///    are fetched in-page (page cookies/auth, blob: URLs included)
///    and played natively in Flutter with playback + mixWithOthers
///    and no duckOthers. The patched play() returns a promise that
///    resolves when native playback completes, and an 'ended' event
///    is dispatched on the element, so Jiten's headword > custom >
///    example-sentence sequencing keeps working. Any failure at any
///    step falls back to the original element play() — reviews must
///    never go silent because the bridge failed.
///
/// No polling. Main WebView only — never the Google popup WebView.
const String _nativeAudioBridgeScript = r'''
(function () {
  function setPlaybackSession() {
    if ('audioSession' in navigator) {
      try { navigator.audioSession.type = 'playback'; } catch (e) {}
    }
  }
  setPlaybackSession();
  window.addEventListener('pageshow', setPlaybackSession);
  document.addEventListener('visibilitychange', function () {
    if (!document.hidden) { setPlaybackSession(); }
  });

  // Document-start scripts can run more than once across SPA
  // navigations in the same frame; patch only once.
  if (window.__jitenNativeBridge) { return; }
  var bridge = { nextId: 1, pending: {}, states: new WeakMap() };
  window.__jitenNativeBridge = bridge;

  function base64Encode(buffer) {
    var bytes = new Uint8Array(buffer);
    var chunk = 0x8000, out = '';
    for (var i = 0; i < bytes.length; i += chunk) {
      out += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    return btoa(out);
  }

  function sourceUrl(el) {
    var u = el.currentSrc || el.getAttribute('src') || '';
    if (u) { return u; }
    var s = el.querySelector('source');
    return s ? (s.getAttribute('src') || '') : '';
  }

  function clearPending(id) {
    var p = bridge.pending[id];
    if (!p) { return; }
    delete bridge.pending[id];
    if (p.watchdog) { clearTimeout(p.watchdog); }
    if (p.observer) { try { p.observer.disconnect(); } catch (e) {} }
    return p;
  }

  // Resolve a pending native play. completed=true dispatches 'ended'
  // (natural finish); completed=false resolves silently (stopped).
  function finishNative(id, completed) {
    var p = clearPending(id);
    if (!p) { return; }
    bridge.states.delete(p.el);
    if (completed) {
      try {
        if (isFinite(p.el.duration) && p.el.duration > 0) {
          p.el.currentTime = p.el.duration;
        }
      } catch (e) {}
      try { p.el.dispatchEvent(new Event('ended')); } catch (e) {}
    }
    p.resolve();
  }

  // Called from Dart when native playback completes for an id.
  window.__jitenNativeAudioDone = function (id, completed) {
    finishNative(id, !!completed);
  };

  // Cancel every other pending native play (single native player:
  // a new clip supersedes the previous one). Only called after the
  // new clip's native playback was confirmed started.
  function cancelOthers(exceptId) {
    Object.keys(bridge.pending).forEach(function (id) {
      if (id !== exceptId) { finishNative(id, false); }
    });
  }

  function stopNativeFor(el) {
    var st = bridge.states.get(el);
    if (!st || st.mode !== 'native') { return; }
    try {
      if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
        window.flutter_inappwebview.callHandler('jitenNativeAudioStop', { id: st.id });
      }
    } catch (e) {}
    var p = clearPending(st.id);
    bridge.states.delete(el);
    if (p) { p.resolve(); }
    try { el.dispatchEvent(new Event('pause')); } catch (e) {}
  }

  async function tryNative(el, id) {
    try {
      var url = sourceUrl(el);
      if (!url) { return false; }
      if (!window.flutter_inappwebview || !window.flutter_inappwebview.callHandler) { return false; }
      var resp = await fetch(url, { credentials: 'include' });
      if (!resp || !resp.ok) { return false; }
      var buf = await resp.arrayBuffer();
      if (!buf || buf.byteLength === 0 || buf.byteLength > 2 * 1024 * 1024) { return false; }
      var contentType = '';
      try { contentType = resp.headers.get('content-type') || ''; } catch (e) {}
      var ok = await window.flutter_inappwebview.callHandler('jitenNativeAudio', {
        id: id,
        base64: base64Encode(buf),
        contentType: contentType,
        volume: (typeof el.volume === 'number' ? el.volume : 1),
        rate: (typeof el.playbackRate === 'number' ? el.playbackRate : 1),
        loop: !!el.loop
      });
      return ok === true;
    } catch (e) { return false; }
  }

  var origPlay = HTMLAudioElement.prototype.play;
  var origPause = HTMLAudioElement.prototype.pause;

  HTMLAudioElement.prototype.play = function () {
    var el = this;
    var existing = bridge.states.get(el);
    if (existing && existing.mode === 'native') {
      // Re-entrant play() while this element is already playing
      // natively: return the same promise.
      return existing.promise;
    }
    if (existing && existing.mode === 'fallback') {
      return origPlay.call(el);
    }
    var id = 'jiten-audio-' + (bridge.nextId++);
    var holder = {};
    holder.promise = (async function () {
      var nativeOk = await tryNative(el, id);
      if (!nativeOk) {
        // Fallback: play through the WebKit element as before.
        // 'playback' page session keeps it audible with the
        // silent switch on (but it may pause other audio).
        bridge.states.set(el, { mode: 'fallback' });
        try { return await origPlay.call(el); }
        finally { bridge.states.delete(el); }
      }
      cancelOthers(id);
      return await new Promise(function (resolve) {
        var observer = null;
        try {
          observer = new MutationObserver(function () {
            // src changed mid-play: stop the native clip.
            stopNativeFor(el);
          });
          observer.observe(el, { attributes: true, attributeFilter: ['src'] });
        } catch (e) { observer = null; }
        // Safety watchdog: a clip that never reports completion
        // (e.g. silent native failure) must not stall sequencing
        // forever. Jiten clips are short TTS; 30s is generous.
        var watchdog = setTimeout(function () { finishNative(id, true); }, 30000);
        bridge.pending[id] = { el: el, resolve: resolve, watchdog: watchdog, observer: observer };
        bridge.states.set(el, { mode: 'native', id: id, promise: holder.promise });
      });
    })();
    return holder.promise;
  };

  HTMLAudioElement.prototype.pause = function () {
    var el = this;
    var st = bridge.states.get(el);
    if (st && st.mode === 'native') {
      stopNativeFor(el);
      return;
    }
    return origPause.call(el);
  };
})();
''';

/// Single-shot backup of the 'playback' page-session assignment,
/// evaluated from Dart on onLoadStop. Kept separate from the full
/// script so re-asserting it does not re-register listeners or
/// re-patch the audio element.
const String _playbackSessionReassert =
    "if ('audioSession' in navigator) { try { navigator.audioSession.type = 'playback'; } catch (e) {} }";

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
  // Black bars top and bottom: the WebView is inset at both ends
  // (SafeArea top: true, bottom: true) over a black Scaffold, so
  // the status bar / Dynamic Island area and the home-indicator
  // area are both solid black, and the site sits fully visible
  // between them, not obscured by the status bar or home indicator.
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  // Light/white status-bar icons, readable on the black top bar.
  // Belt-and-braces: the same style is also owned by an
  // AnnotatedRegion in the widget tree (see build), and by the
  // Info.plist keys set in CI (UIViewControllerBasedStatusBarAppearance
  // = NO + UIStatusBarStyle = UIStatusBarStyleLightContent), because
  // this call alone did not take effect on-device in v0.1.2.
  SystemChrome.setSystemUIOverlayStyle(_lightStatusBarStyle);
  await configureAudioSession();
  runApp(const JitenWrapperApp());
}

class JitenWrapperApp extends StatefulWidget {
  const JitenWrapperApp({super.key});

  @override
  State<JitenWrapperApp> createState() => _JitenWrapperAppState();
}

class _JitenWrapperAppState extends State<JitenWrapperApp>
    with WidgetsBindingObserver {
  /// The currently open popup window (e.g. the Google Identity Services
  /// sign-in popup), if any. Null when no popup is shown.
  CreateWindowAction? _popupAction;

  /// Main WebView controller, for notifying the page when native
  /// playback completes.
  InAppWebViewController? _webViewController;

  /// Single native player for bridged Jiten clips.
  late final AudioPlayer _nativePlayer;

  /// audioplayers-side session config: playback + mixWithOthers,
  /// deliberately without duckOthers. Applied per player and on
  /// every play(); agrees with configureAudioSession() above, so
  /// whichever config is applied last, the session stays the same.
  late final AudioContext _nativeAudioContext;

  StreamSubscription<void>? _nativeCompleteSub;

  /// Id of the clip currently playing natively, if any.
  String? _activeNativeId;

  /// Whether the active native clip is looping (onPlayerComplete
  /// fires on every loop iteration and must not end the clip).
  bool _nativeLooping = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _nativePlayer = AudioPlayer();
    _nativeAudioContext = AudioContextConfig(
      focus: AudioContextConfigFocus.mixWithOthers,
      respectSilence: false,
    ).build();
    unawaited(_nativePlayer.setAudioContext(_nativeAudioContext));
    _nativeCompleteSub =
        _nativePlayer.onPlayerComplete.listen(_onNativeComplete);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_nativeCompleteSub?.cancel());
    unawaited(_nativePlayer.stop());
    unawaited(_nativePlayer.dispose());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // WebKit can reset the session while backgrounded; re-apply on return.
    if (state == AppLifecycleState.resumed) {
      unawaited(configureAudioSession());
    }
    // Stop any bridged clip when backgrounded; the page's pending
    // promise is released by its 30s watchdog if still waiting.
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      _activeNativeId = null;
      _nativeLooping = false;
      unawaited(_nativePlayer.stop());
    }
  }

  void _onNativeComplete(void _) {
    if (_nativeLooping) {
      // Loop iteration, not the end of the clip.
      return;
    }
    final String? id = _activeNativeId;
    _activeNativeId = null;
    if (id == null) {
      return;
    }
    _notifyNativeDone(id, completed: true);
  }

  Future<void> _notifyNativeDone(String id, {required bool completed}) async {
    final InAppWebViewController? controller = _webViewController;
    if (controller == null) {
      return;
    }
    try {
      await controller.evaluateJavascript(
        source:
            'window.__jitenNativeAudioDone && window.__jitenNativeAudioDone(${jsonEncode(id)}, ${completed ? 'true' : 'false'})',
      );
    } catch (_) {
      // Page gone or bridge not installed; nothing to notify.
    }
  }

  /// Play bridged clip bytes natively. Returns true only if native
  /// playback actually started; any failure returns false so the
  /// page falls back to the WebKit element instead of going silent.
  Future<bool> _playNative(Map<String, dynamic> data) async {
    try {
      final Object? rawId = data['id'];
      final Object? rawBase64 = data['base64'];
      if (rawId is! String || rawBase64 is! String) {
        return false;
      }
      final Uint8List bytes = base64Decode(rawBase64);
      if (bytes.isEmpty || bytes.length > 2 * 1024 * 1024) {
        return false;
      }
      final double volume =
          ((data['volume'] as num?)?.toDouble() ?? 1.0).clamp(0.0, 1.0);
      final double rate =
          ((data['rate'] as num?)?.toDouble() ?? 1.0).clamp(0.25, 4.0);
      final bool loop = data['loop'] == true;

      // Stop any clip already playing, then claim the player.
      _activeNativeId = null;
      _nativeLooping = false;
      try {
        await _nativePlayer.stop();
      } catch (_) {}
      await configureAudioSession();
      _activeNativeId = rawId;
      _nativeLooping = loop;
      await _nativePlayer.setReleaseMode(
        loop ? ReleaseMode.loop : ReleaseMode.stop,
      );
      await _nativePlayer.setVolume(volume);
      await _nativePlayer.setPlaybackRate(rate);
      String? mimeType =
          (data['contentType'] as String?)?.split(';').first.trim();
      if (mimeType == null || !mimeType.startsWith('audio/')) {
        mimeType = null;
      }
      await _nativePlayer.play(
        BytesSource(bytes, mimeType: mimeType),
        ctx: _nativeAudioContext,
      );
      return true;
    } catch (_) {
      _activeNativeId = null;
      _nativeLooping = false;
      return false;
    }
  }

  Future<bool> _stopNative(Map<String, dynamic> data) async {
    final Object? rawId = data['id'];
    if (rawId is String && _activeNativeId == rawId) {
      _activeNativeId = null;
      _nativeLooping = false;
    }
    try {
      await _nativePlayer.stop();
    } catch (_) {}
    return true;
  }

  Future<void> _stopNativeForNavigation() async {
    _activeNativeId = null;
    _nativeLooping = false;
    try {
      await _nativePlayer.stop();
    } catch (_) {}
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
                    source: _nativeAudioBridgeScript,
                    injectionTime:
                        UserScriptInjectionTime.AT_DOCUMENT_START,
                    forMainFrameOnly: true,
                  ),
                ]),
                onWebViewCreated: (controller) {
                  _webViewController = controller;
                  controller.addJavaScriptHandler(
                    handlerName: 'jitenNativeAudio',
                    callback: (List<dynamic> args) async {
                      if (args.isEmpty || args.first is! Map) {
                        return false;
                      }
                      return _playNative(
                        Map<String, dynamic>.from(args.first as Map),
                      );
                    },
                  );
                  controller.addJavaScriptHandler(
                    handlerName: 'jitenNativeAudioStop',
                    callback: (List<dynamic> args) async {
                      if (args.isEmpty || args.first is! Map) {
                        return false;
                      }
                      return _stopNative(
                        Map<String, dynamic>.from(args.first as Map),
                      );
                    },
                  );
                },
                onLoadStart: (controller, url) async {
                  // Navigation supersedes any bridged clip.
                  await _stopNativeForNavigation();
                },
                onLoadStop: (controller, url) async {
                  // Backup re-assert of 'playback' after each load.
                  try {
                    await controller.evaluateJavascript(
                      source: _playbackSessionReassert,
                    );
                  } catch (_) {
                    // Audio injection is best-effort; never break loads.
                  }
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
                    key: ValueKey(
                      'popup-${popupAction.windowId}',
                    ),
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
