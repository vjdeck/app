#!/bin/zsh
# Retakes the vjdeck.github.io screenshots from an isolated copy of VJDeck.
#
#   scripts/site-screenshots/capture.sh [--app /Applications/VJDeck.app] [--work DIR] [--site DIR]
#                                       [--only decks|browser]
#
# --app   the VJDeck build to photograph (default /Applications/VJDeck.app)
# --work  scratch folder for media, the app copy and raw captures (kept for reruns)
# --site  a vjdeck.github.io checkout; the finished images are copied to its images/
# --only  run one session and keep the other's raw captures from an earlier run
#
# Everything runs in the background through Accessibility actions on the copy's own
# windows: no mouse, no keystrokes, no focus change. Windows still appear on the main
# display while it runs. See README.md for what each step does and why.
set -euo pipefail

HERE=${0:A:h}
APP_SRC=/Applications/VJDeck.app
WORK=${TMPDIR:-/tmp/}vjdeck-site-shots
SITE=
ONLY=
while (( $# )); do
  case $1 in
    --app) APP_SRC=${2:A}; shift 2 ;;
    --work) WORK=${2:A}; shift 2 ;;
    --site) SITE=${2:A}; shift 2 ;;
    --only) ONLY=$2; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done

BID=com.bada.VJDeck.shots
COPY="$WORK/VJDeck Shots.app"
HOMEDIR=$WORK/home
MEDIA=$WORK/media
RAW=$WORK/raw
OUT=$WORK/out
BIN=$WORK/bin
SUPPORT="$HOMEDIR/Library/Application Support/VJDeck"
WAVEFORMS="$HOMEDIR/Library/Caches/VJDeck/waveforms"
SINTEL="$MEDIA/Sintel - Blender Open Movie.mp4"
TEARS="$MEDIA/Tears of Steel - Blender Open Movie.mp4"
CHARGE="$MEDIA/Charge - Blender Open Movie.mp4"
SHADERTOY_URL='https://www.shadertoy.com/embed/mtyGWy?gui=true&t=12&paused=false&muted=true'
YOUTUBE_URL='https://www.youtube.com/watch?v=WhWc3b3KhnY' # Spring, Blender Studio, CC BY, 7:44
OSC_PORT=47999
DEVTOOLS_PORT=47998 # the copy's CEF DevTools, browser session only (127.0.0.1)
BLACKHOLE='{"device":{"uid":"BlackHole2ch_UID","name":"BlackHole 2ch"}}'

# Window layout in points on the main display. The hero image keeps these positions.
# The browser's minimum size is 700x480 and the playlist's minimum height is 333.
MO=(40 80 578 480)    # Master Output
D1=(40 572)           # Deck 1 (578x164, or 578x200 with hot cues)
D2=(40 748)           # Deck 2
BR=(630 80 700 480)   # Web Browser
PL=(630 572 700 340)  # Playlist

log() { print -r -- $'\e[36m==>\e[0m' "$*"; }
ax() { "$BIN/ax" "$@"; }

# ---------------------------------------------------------------- setup

build_tools() {
  mkdir -p "$BIN"
  local src
  for src in ax seed-library; do
    if [[ ! -x $BIN/$src || $HERE/$src.swift -nt $BIN/$src ]]; then
      swiftc -O "$HERE/$src.swift" -o "$BIN/$src"
    fi
  done
}

make_copy() {
  # A copy with its own bundle id keeps the user's defaults untouched; CFFIXED_USER_HOME
  # (set at launch) moves Application Support and Caches into $HOMEDIR.
  if [[ -d $COPY && ! $APP_SRC/Contents/MacOS/VJDeck -nt $COPY/Contents/MacOS/VJDeck ]]; then return; fi
  rm -rf "${COPY:?}"
  ditto "$APP_SRC" "$COPY"
  local plist="$COPY/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BID" "$plist"
  # No vjdeck:// registration, so links keep opening the real app.
  /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$plist" 2>/dev/null || true
  codesign --force -s - --preserve-metadata=entitlements,flags,runtime "$COPY" 2>/dev/null
}

reset_state() { # <browser url>
  rm -rf "${HOMEDIR:?}"
  mkdir -p "$SUPPORT" "$WAVEFORMS"
  defaults delete $BID >/dev/null 2>&1 || true
  "$BIN/seed-library" "$SUPPORT/playlists.json" "Open Movies" "$SINTEL" "$TEARS" "$CHARGE" >/dev/null
  # Hot cues, markers and a loop range, as if they had been set by hand.
  python3 "$HERE/seed-cues.py" "$WAVEFORMS" "$SINTEL" \
    --hotcues 0.06,0.19,0.31,0.43,0.55,0.66,0.78 --markers 0.13,0.49 --range 0,0.8667 >/dev/null
  python3 "$HERE/seed-cues.py" "$WAVEFORMS" "$TEARS" \
    --hotcues 0.12,0.27,0.40,0.52,0.61,0.74 --markers 0.33,0.69 --range 0,0.8667 >/dev/null
  local d=(defaults write $BID)
  $d VJDeck.tutorialShown.rateFaderV2 -bool true
  $d NSQuitAlwaysKeepsWindows -bool false
  $d masterOutputBlendMode -int 3 # Wipe
  $d masterOutputCrossfade -float 0.5
  $d masterOutputDeckA -int 1
  $d masterOutputDeckB -int 2
  $d webBrowserLastURL -string "$1"
  # Deck audio goes to BlackHole 2ch, so nothing plays out loud, and Auto Sync listens there.
  $d audioOutputDeviceSelection -data "$(print -rn -- $BLACKHOLE | xxd -p | tr -d '\n')"
  $d audioInputDeviceSelection -data "$(print -rn -- $BLACKHOLE | xxd -p | tr -d '\n')"
  # OSC drives what has no Accessibility control: Deck 1's rate fader and Deck 2's volume.
  $d oscEnabled -bool true
  $d oscPort -int $OSC_PORT
  local map='{"action":"%s","inputKind":"osc","channel":255,"noteOrCC":0,"isCC":true,"deviceID":0,"deviceName":"All","oscAddress":"%s","relativeDirection":1}'
  $d OSCMappings_deck1 -data "$(printf "[$map]" "Rate Fader" /shots/deck1/rate | xxd -p | tr -d '\n')"
  $d OSCMappings_deck2 -data "$(printf "[$map]" "Volume" /shots/deck2/volume | xxd -p | tr -d '\n')"
}

# ---------------------------------------------------------------- app control

P=
MIC_WATCH=
launch() { # [app arguments]: passed on to CEF as well
  log "launching the copy"
  open -g -n -a "$COPY" --env CFFIXED_USER_HOME="$HOMEDIR" --args "$@"
  # Each new ad-hoc signature asks for the microphone (Auto Sync). Allow it for this copy only.
  "$HERE/allowmic.sh" 900 >>"$WORK/allowmic.log" 2>&1 &
  MIC_WATCH=$!
  local i
  for i in {1..50}; do
    P=$(pgrep -f "$COPY/Contents/MacOS/VJDeck" | head -1) && [[ -n $P ]] && break
    sleep 0.2
  done
  [[ -n $P ]] || { echo "the copy did not start" >&2; exit 1; }
  ax waitfor $P 0 "Play/Pause" 30 >/dev/null
}

quit_app() {
  [[ -n $P ]] && kill -0 $P 2>/dev/null && "$HERE/quit.sh" $P
  [[ -n $MIC_WATCH ]] && kill $MIC_WATCH 2>/dev/null || true
  P= MIC_WATCH=
}

cleanup() {
  quit_app || true
  defaults delete $BID >/dev/null 2>&1 || true
  rm -f ~/Library/Preferences/$BID.plist
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$COPY" 2>/dev/null || true
}

win() { ax index $P "$@"; }                 # AX index of the window at x y
cgid() { ax cgid $P "$@"; }                 # CGWindowID of the window at x y
shoot() { screencapture -x -o -l "$(cgid $1 $2)" "$RAW/$3.png"; }  # x y name

place_new_deck() { # x y: move the deck window that is not yet placed
  local line idx
  for line in "${(@f)$(ax axwins $P)}"; do
    [[ $line == *VJDeck.deck* ]] || continue
    [[ $line == *"@${D1[1]},${D1[2]} "* || $line == *"@${D2[1]},${D2[2]} "* ]] && continue
    idx=${line%% *}
    ax frame $P $idx $1 $2 0 0 >/dev/null
    return
  done
  echo "no unplaced deck window" >&2; exit 1
}

open_window() { # menu item, x y w h
  ax menu $P Open "$1" >/dev/null
  sleep 1.5
  local idx=$(ax axwins $P | awk -v t="Title=$1" 'index($0, t) {print $1; exit}')
  ax frame $P $idx $2 $3 $4 $5 >/dev/null
}

load() { # deck file
  local url="vjdeck://load?deck=$1&file=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$2")"
  open -g -a "$COPY" "$url"
}

deck() { # deck number -> AX index
  if [[ $1 == 1 ]]; then win ${D1[1]} ${D1[2]}; else win ${D2[1]} ${D2[2]}; fi
}

press() { ax pressf $P "$(deck $1)" "$2" >/dev/null; }  # deck, help/label text

hot_cue() { # deck n: jump to hot cue n (it plays), with the hot cue row left as it was
  local shown=0
  ax find $P "$(deck $1)" "Hot Cue $2 —" | grep -q AXButton && shown=1
  (( shown )) || { press $1 "Show 8 hot cue"; sleep 0.5; }
  press $1 "Hot Cue $2 —"
  (( shown )) || { sleep 0.3; press $1 "Hide hot cue"; }
}

pause_deck() { # deck: pause only when playing (the button toggles)
  [[ $(playing $1) == 1 ]] && press $1 "Play/Pause"
  return 0
}

clock() { ax find $P "$(deck $1)" ":" | grep -o 'value=[0-9][0-9]:[0-9][0-9]' | head -1; }

playing() { # deck -> 1 while its clock advances
  local a=$(clock $1)
  sleep 1.2
  [[ $a != $(clock $1) ]] && echo 1 || echo 0
}

osc() { # address float
  python3 - "$OSC_PORT" "$1" "$2" <<'PY'
import socket, struct, sys
pad = lambda b: b + b'\0' * (4 - len(b) % 4)
port, addr, value = int(sys.argv[1]), sys.argv[2], float(sys.argv[3])
msg = pad(addr.encode()) + pad(b',f') + struct.pack('>f', value)
socket.socket(socket.AF_INET, socket.SOCK_DGRAM).sendto(msg, ('127.0.0.1', port))
PY
}

wait_clock() { # deck mm:ss: until the deck's position reaches that time
  local i t
  for i in {1..400}; do
    t=$(clock $1); t=${t#value=}
    [[ -n $t && ! $t < $2 ]] && return 0
    sleep 0.5
  done
  echo "Deck $1 never reached $2" >&2
  return 1
}

wait_ready() { ax waitfor $P "$(deck $1)" Ready 90 >/dev/null; }

wait_synced() { # deck window x y: until the Auto Sync glyph turns green
  local i
  for i in {1..40}; do
    shoot $1 $2 sync-poll
    python3 - "$RAW/sync-poll.png" <<'PY' && return 0
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert('RGB')
# The Auto Sync button sits at the right end of the transport row.
box = im.crop((958, 258, 1046, 318))
green = sum(1 for r, g, b in zip(*[iter(box.tobytes())] * 3) if g > 150 and r < 120 and b < 150)
sys.exit(0 if green > 25 else 1)
PY
    sleep 1
  done
  echo "Auto Sync never locked" >&2
  return 1
}

# ---------------------------------------------------------------- shots

session_decks() {
  reset_state "$SHADERTOY_URL"
  launch
  ax frame $P 0 ${D1[1]} ${D1[2]} 0 0 >/dev/null
  ax menu $P Open "New Deck" >/dev/null
  sleep 1.5
  place_new_deck ${D2[1]} ${D2[2]}

  log "sync.png: Deck 2 follows Deck 1's audio at +2%"
  load 1 "$TEARS"; load 2 "$TEARS"
  wait_ready 1; wait_ready 2
  osc /shots/deck2/volume 0     # Deck 2 stays silent, so Auto Sync hears only Deck 1
  osc /shots/deck1/rate 0.6     # +2.0% with the default ±10% fader
  hot_cue 1 5     # a loud stretch, so the waveform has body
  hot_cue 2 2
  sleep 2
  press 2 "Auto Sync"
  wait_synced ${D2[1]} ${D2[2]}
  # Auto Sync keeps trimming the rate to hold phase, so the badge wanders around the
  # reference's own rate. Keep a picture only when the badge reads x1.02 right before
  # and right after it.
  local d2=$(deck 2) id=$(cgid ${D2[1]} ${D2[2]}) tries ok=0
  for tries in {1..30}; do
    ax waitfor $P $d2 "x1.02" 30 >/dev/null || break
    screencapture -x -o -l $id "$RAW/sync.png"
    ax find $P $d2 "x1.02" | grep -q 'value=x1\.02' && { ok=1; break; }
  done
  (( ok )) || echo "the rate badge never held x1.02 for a picture" >&2
  press 2 "Auto Sync"
  osc /shots/deck1/rate 0.5
  osc /shots/deck2/volume 1
  pause_deck 1; pause_deck 2

  log "waveform.png: hot cues, markers and a loop on Deck 1"
  load 1 "$SINTEL"
  wait_ready 1
  sleep 1
  press 1 "Show 8 hot cue"
  sleep 0.5
  hot_cue 1 7
  sleep 2.5
  pause_deck 1
  sleep 0.5
  shoot ${D1[1]} ${D1[2]} hotcues
  press 1 "Hide hot cue"
  sleep 0.5

  log "midi.png: input mapping mode"
  hot_cue 1 5
  sleep 2
  pause_deck 1
  ax pressin $P "$(deck 1)" 436 143 >/dev/null   # the 🔗 mapping button
  sleep 1
  shoot ${D1[1]} ${D1[2]} midi
  ax pressin $P "$(deck 1)" 436 143 >/dev/null
  sleep 0.5

  log "master-output.png: Wipe between Deck 1 and Deck 2"
  hot_cue 1 6
  hot_cue 2 6
  open_window "Master Output" ${MO[1]} ${MO[2]} 680 460
  sleep 3
  pause_deck 1; pause_deck 2
  sleep 1
  shoot ${MO[1]} ${MO[2]} master-output

  log "hero.png: a Shadertoy canvas on Deck 2 next to Deck 1, the mix and the playlist"
  ax frame $P "$(win ${MO[1]} ${MO[2]})" ${MO[@]} >/dev/null
  open_window Playlist ${PL[@]}
  open_window "Web Browser" ${BR[@]}
  local br=$(win ${BR[1]} ${BR[2]})
  # A fresh profile sometimes gets Cloudflare's check ("Just a moment...") first; it
  # usually clears by itself, or after a reload.
  if ! ax waitfor $P $br "Embed - Shadertoy" 45 >/dev/null; then
    ax pressf $P $br "Reload" >/dev/null
    ax waitfor $P $br "Embed - Shadertoy" 60 >/dev/null || { echo "Shadertoy never loaded" >&2; return 1; }
  fi
  sleep 3
  ax pressx $P $br "Canvas" >/dev/null
  sleep 1
  ax pressf $P $br "Connect this tab to Deck 2" >/dev/null
  sleep 4
  hot_cue 1 7
  sleep 3
  pause_deck 1
  sleep 1
  local w
  print -l "hero-master ${MO[1]} ${MO[2]}" "hero-deck1 ${D1[1]} ${D1[2]}" "hero-deck2 ${D2[1]} ${D2[2]}" \
    "hero-browser ${BR[1]} ${BR[2]}" "hero-playlist ${PL[1]} ${PL[2]}" > "$RAW/hero-layout.txt"
  for w in "${MO[1]} ${MO[2]} hero-master" "${BR[1]} ${BR[2]} hero-browser" "${D1[1]} ${D1[2]} hero-deck1" \
           "${D2[1]} ${D2[2]} hero-deck2" "${PL[1]} ${PL[2]} hero-playlist"; do
    shoot ${=w}
  done
  quit_app
}

session_browser() {
  log "web-browser.png: a YouTube video on Deck 1"
  reset_state "$YOUTUBE_URL"
  launch --remote-debugging-port=$DEVTOOLS_PORT
  ax frame $P 0 ${D1[1]} ${D1[2]} 0 0 >/dev/null
  open_window "Web Browser" 40 80 960 640
  local br=$(win 40 80)
  ax waitfor $P $br "Connect this tab to Deck 1" 30 >/dev/null
  sleep 8
  ax pressx $P $br "Video" >/dev/null
  ax pressf $P $br "Connect this tab to Deck 1" >/dev/null
  # The deck shows the waveform once the page's audio has been analyzed.
  ax waitfor $P "$(deck 1)" Ready 120 >/dev/null || true
  wait_clock 1 02:22   # the girl in close-up, as on the previous site image
  # YouTube shows its player controls while the mouse is over the player. Paused, they
  # stay up. hover.py moves the page's pointer over DevTools; the real cursor stays put.
  pause_deck 1
  sleep 2   # the pause icon fades out
  python3 "$HERE/hover.py" $DEVTOOLS_PORT youtube.com/watch '#movie_player' 0.5 0.4
  sleep 1
  shoot 40 80 browser
  shoot ${D1[1]} ${D1[2]} browser-deck
  quit_app
}

# ---------------------------------------------------------------- main

mkdir -p "$WORK" "$RAW" "$OUT"
build_tools
"$HERE/fetch-media.sh" "$MEDIA" >/dev/null
make_copy
{
  if [[ $ONLY == (|decks) ]]; then session_decks; fi
  if [[ $ONLY == (|browser) ]]; then session_browser; fi
} always {
  cleanup  # also after a failed step: quit the copy, drop its defaults
}
python3 "$HERE/compose.py" "$RAW" "$OUT"
if [[ -n $SITE ]]; then
  cp "$OUT"/*.png "$SITE/images/"
  log "copied to $SITE/images"
fi
log "done: $OUT"
