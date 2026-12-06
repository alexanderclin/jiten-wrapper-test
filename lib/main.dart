import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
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
        body: Stack(
          children: [
            SafeArea(
              child: InAppWebView(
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
            ),
            if (popupAction != null)
              Positioned.fill(
                child: Scaffold(
                  appBar: AppBar(
                    title: const Text('Sign in'),
                    leading: IconButton(
                      icon: const Icon(Icons.close),
                      tooltip: 'Close',
                      onPressed: _closePopup,
                    ),
                  ),
                  body: SafeArea(
                    child: InAppWebView(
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
              ),
          ],
        ),
      ),
    );
  }
}
