import 'dart:async';
import 'dart:collection';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Configure the iOS audio session so WebView audio mixes with other
/// apps' audio instead of interrupting it.
///
/// Playback category keeps Jiten audio audible with the silent switch
/// on; mixWithOthers lets music / PiP keep playing underneath it.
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
/// Sets the page audio session to 'ambient' so Jiten's Web Audio /
/// HTML audio can mix with other apps' audio instead of taking the
/// playback session and pausing it. Re-asserted on pageshow and on
/// visibilitychange (when visible) so SPA navigation and page
/// lifecycle events do not silently drop it. No polling, ambient
/// only — never 'transient' or 'playback'. The native
/// audio_session configuration above is kept untouched alongside it.
const String _ambientAudioSessionScript = '''
(function () {
  function setAmbient() {
    if ('audioSession' in navigator) {
      try { navigator.audioSession.type = 'ambient'; } catch (e) {}
    }
  }
  setAmbient();
  window.addEventListener('pageshow', setAmbient);
  document.addEventListener('visibilitychange', function () {
    if (!document.hidden) { setAmbient(); }
  });
})();
''';

/// Single-shot backup of the same assignment, evaluated from Dart on
/// onLoadStop. Kept separate from the full script so re-asserting it
/// does not register duplicate pageshow/visibilitychange listeners.
const String _ambientAudioSessionReassert =
    "if ('audioSession' in navigator) { try { navigator.audioSession.type = 'ambient'; } catch (e) {} }";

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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // WebKit can reset the session while backgrounded; re-apply on return.
    if (state == AppLifecycleState.resumed) {
      unawaited(configureAudioSession());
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
                // Ambient audio-session injection, main WebView only.
                // Not added to the Google popup WebView.
                initialUserScripts: UnmodifiableListView<UserScript>([
                  UserScript(
                    source: _ambientAudioSessionScript,
                    injectionTime:
                        UserScriptInjectionTime.AT_DOCUMENT_START,
                    forMainFrameOnly: true,
                  ),
                ]),
                onLoadStop: (controller, url) async {
                  // Backup re-assert of 'ambient' after each load.
                  try {
                    await controller.evaluateJavascript(
                      source: _ambientAudioSessionReassert,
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
