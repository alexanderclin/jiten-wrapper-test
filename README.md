# Jiten Wrapper Test

Minimal Flutter web-wrapper test for https://jiten.moe/.

The wrapper plays Jiten review clips and the system voice through
AVFoundation. It activates an iOS `playback` session with `mixWithOthers`
for each clip, so Jiten can be audible in Silent Mode while a video from
another app keeps playing in Picture in Picture. Jiten's Ogg Opus clips
can be decoded offline before native playback. If a clip can't be played,
the wrapper reports the error and keeps the other app's audio playing.
Login and site storage work through the WebView.

This is a test build only: default Flutter icon, no extra features,
unsigned IPA built by GitHub Actions for sideloading.

To verify on iPhone, turn on Silent Mode and start PiP in another app.
Open Jiten, then play a generated voice, a saved card clip, and the
system voice. Confirm each is audible and PiP continues at the same
volume. Advance cards during a clip to check that the next card's audio
plays without waiting for the cancelled clip.
