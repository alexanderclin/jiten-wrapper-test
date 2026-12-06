# Jiten iOS Wrapper

Minimal Flutter web-wrapper test for https://jiten.moe/.

The wrapper plays Jiten review clips and the system voice through
AVFoundation. It activates an iOS `playback` session with `mixWithOthers`
for each clip, so Jiten can be audible in Silent Mode while a video from
another app keeps playing in Picture in Picture. Jiten's Ogg Opus clips
can be decoded offline before native playback. If a clip can't be played,
the wrapper reports the error and keeps the other app's audio playing.
Login and site storage work through the WebView.

GitHub Actions builds an unsigned IPA for sideloading. The app icon uses
[Jiten's favicon artwork](https://github.com/Sirush/Jiten/blob/ec87a4d8390dfd941583c6e1eed6c1a6c7963d89/Jiten.Web/public/favicon.svg)
on the white background from the site's manifest. The
[upstream license](branding/Jiten-icon-LICENSE.txt) ships with the app.

To verify on iPhone, turn on Silent Mode and start PiP in another app.
Open Jiten, then play a generated voice, a saved card clip, and the
system voice. Confirm each is audible and PiP continues at the same
volume. Advance cards during a clip to check that the next card's audio
plays without waiting for the cancelled clip.
