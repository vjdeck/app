# Site screenshots

Retakes the VJDeck screenshots on [vjdeck.github.io](https://vjdeck.github.io):
`hero.png`, `master-output.png`, `effects.png`, `web-browser.png`, `waveform.png`, `cue-list.png` and `dashboard.png`.

```sh
scripts/site-screenshots/capture.sh --site ~/Documents/GitHub/vjdeck.github.io
```

- `--app` picks the build to photograph. The default is `/Applications/VJDeck.app`.
- `--work` is the scratch folder. The default is `$TMPDIR/vjdeck-site-shots`. Media, the app copy and the raw captures stay there between runs.
- `--site` copies the finished images into that checkout's `images/`. Without it they stay in `<work>/out`.

A run takes about a minute and a half once the film and the app copy are in place (the first run downloads and converts the film and copies the app). Each step logs the seconds since the start. Review the images before committing them to the site.

## Requirements

- macOS with Accessibility permission for the terminal that runs the script.
- `ffmpeg` and Python 3 with Pillow.
- BlackHole 2ch. The decks play into it, so nothing plays out loud, and Auto Sync listens to it.
- macOS 27 or later, for the BPM and the beat lines.
- A display of at least 2460×1400 points. Keep other apps' windows off its left 1420 points during the run.
- An internet connection for the media download, YouTube and Shadertoy.

## How it works

The script does not touch the user's VJDeck data or settings:

- It copies the app to `<work>/VJDeck Shots.app` with the bundle id `com.bada.VJDeck.shots`, so its defaults are separate. It also removes the `vjdeck://` registration, so links keep opening the real app. The defaults are deleted at the end.
- It launches the copy once, with `CFFIXED_USER_HOME=<work>/home`, so Application Support, Caches and the Chromium profile go there.
- Before the launch it writes the show the pictures are of:
  - `seed-show.py`: the effects and presets, the cue list "Friday Night", the Dashboard profiles "Live" and "Mixer" with the mappings of "Mixer", and the layers. A record the app cannot read is dropped without an error, so look at the pictures after changing one.
  - `seed-cues.py`: the film's hot cues, markers and playback range, as pending waveform metadata.
  - Settings: the A/B crossfader on Deck 1, BlackHole as the audio output and input, MIDI Clock out off, the browser's start page, and OSC mappings.

It never sends mouse or keyboard input. `ax.swift` presses buttons and menu items with Accessibility actions on the copy's own windows, moves and sizes the windows, and finds each window's CGWindowID so `screencapture -l` takes that window alone. The windows show up on the main display while it runs.

Two controls have no Accessibility element: Deck 2's rate fader and Deck 1's volume. OSC sets them.

The copy is launched with `--remote-debugging-port`, which the app passes on to CEF. `devtools.py` uses that DevTools port to open YouTube in the shader's tab, to seek the YouTube video straight to the frame it needs, and to move the page's own mouse pointer over the player, so YouTube shows its controls. The real cursor does not move. The port only listens on 127.0.0.1 and closes when the copy quits.

The script waits on what it can see rather than for fixed times: `ax` polls for an element or a window, and the script keeps track of which decks play instead of watching their clocks. The fixed sleeps left let the film play on from a hot cue to the scene in the picture. Windows of a playing show are captured at the same moment (`shoot_all`).

### Shots

1. **hero.png**: *Coffee Run* on Deck 1, a Shadertoy shader on Deck 2 as a Screen layer, a title and a clock on two mini decks, with Glow and RGB Shift on Master. Master Output, both decks, Layers, Effects, BPM Clock and the Dashboard stand side by side on a dark backdrop.
2. **master-output.png**: Master Output at 680×460 with the Layers window over its corner.
3. **effects.png**: Layers off and Kaleidoscope on, with the Effects window and Deck 1, which shows the film as it is.
4. **dashboard.png**: the "Mixer" profile in mapping mode, behind "Live" from the hero shot.
5. **cue-list.png**: the Timecode runs from 00:00 and the cue list starts the film, the layers and the Neon preset. The picture is taken at 00:26, six seconds before the next cue. The two windows move to the front left first: they draw their time only while they can be seen.
6. **waveform.png**: both decks load the film. Deck 2 plays at +2% and Deck 1 is muted, then Deck 1 starts Auto Sync and locks to what it hears (`x1.02`). It stays muted for the capture: hearing itself too would pull the rate off. The BPM Clock follows it below.
7. **web-browser.png**: the same tab opens *Spring* on YouTube, seeks it to 02:20 and connects it to Deck 1 in Video mode. Once the deck has analyzed the page's audio ("Analyzing waveform..." goes away), `devtools.py` pauses the video at 02:22 and puts the page's pointer over the player, so YouTube's controls show over the video.

`compose.py` only places and scales whole windows. In the detail images it draws a shadow and a thin edge around them, so one window stands out from the one behind it. Nothing inside a window is edited.

## Media

`fetch-media.sh` downloads *Coffee Run* (Blender Studio, CC BY) from YouTube and crops it to 16:9, so it fills Master Output. VJDeck finds a steady 140.5 BPM in it. The browser shots use *Spring* (Blender Studio, CC BY) on YouTube and [Shader Art Coding Introduction](https://www.shadertoy.com/view/mtyGWy) by kishimisu on Shadertoy.

## When something breaks

- Each step waits for something it can see, such as the deck's "Ready" badge, the Shadertoy tab title or the green Auto Sync glyph, and stops with a message if it never comes. The copy is then quit and its defaults removed. A copy left over from an interrupted run is quit at the next start.
- YouTube sometimes reloads the page while it loads. `devtools.py` connects again and retries.
- Shadertoy sometimes shows Cloudflare's "Just a moment..." page to a fresh profile. The script waits, reloads once, and gives up if the page still doesn't load.
- A new copy of the app (a new build) asks for microphone access once. `allowmic.sh` clicks Allow on that prompt and only for "VJDeck Shots".
- Positions inside the deck window (the 🔗 button, the Auto Sync glyph) are fixed points. Update them in `capture.sh` if the deck layout changes.
