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

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Jiten Test',
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: SafeArea(
          child: InAppWebView(
            initialUrlRequest: URLRequest(
              url: WebUri('https://jiten.moe/'),
            ),
            initialSettings: InAppWebViewSettings(
              javaScriptEnabled: true,
              mediaPlaybackRequiresUserGesture: false,
              allowsInlineMediaPlayback: true,
              allowsBackForwardNavigationGestures: true,
              useShouldOverrideUrlLoading: true,
            ),
            shouldOverrideUrlLoading: (controller, navigationAction) async {
              // Keep all navigation inside the WebView so Jiten login
              // and in-site links keep working.
              return NavigationActionPolicy.ALLOW;
            },
          ),
        ),
      ),
    );
  }
}
