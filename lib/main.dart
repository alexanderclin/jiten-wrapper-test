import 'dart:async';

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

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Edge-to-edge: the WebView extends under the status bar and home
  // indicator instead of being inset by SafeArea (which showed as
  // white bars). The site itself fills the top of the screen.
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  // Jiten's header bar is dark indigo (#312e81, see main.css
  // .app-header-bar) with white text in both site themes, so the
  // status-bar icons must be light to stay readable over it.
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
      systemNavigationBarColor: Colors.transparent,
    ),
  );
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
      // (overscroll bounce) and during load. Jiten's header color
      // (#312e81, .app-header-bar in main.css), so the top never
      // shows white. No JS injection, no guessed chrome color.
      underPageBackgroundColor: const Color(0xFF312E81),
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
      home: Scaffold(
        // The Scaffold background is only visible while the page
        // loads; use Jiten's header color so there is no white flash.
        backgroundColor: const Color(0xFF312E81),
        extendBody: true,
        body: Stack(
          children: [
            InAppWebView(
              initialUrlRequest: URLRequest(
                url: WebUri('https://jiten.moe/'),
              ),
              initialSettings: _mainSettings(),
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
                  // No SafeArea: the popup WebView also extends to the
                  // screen edges, like the main one.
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
    );
  }
}
