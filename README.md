# Jiten Wrapper Test

Minimal Flutter web-wrapper test for https://jiten.moe/.

Purpose: test whether a native Flutter wrapper (WKWebView via
`flutter_inappwebview`, as the Renshuu iOS app uses) changes iOS
audio-session behavior compared with Safari, where Jiten reviews pause
music / Picture in Picture. The wrapper sets the audio session to
playback with `mixWithOthers` before the WebView loads, and re-applies
it on app resume. No credentials are baked in; login happens in the
WebView, and cookies/storage persist via WebView defaults.

This is a test build only: default Flutter icon, no extra features,
unsigned IPA built by GitHub Actions for sideloading.
