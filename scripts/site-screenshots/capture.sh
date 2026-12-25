#!/bin/zsh
# Retakes the vjdeck.github.io screenshots from an isolated copy of VJDeck.
#
#   scripts/site-screenshots/capture.sh [--app /Applications/VJDeck.app] [--work DIR] [--site DIR]
#
# --app   the VJDeck build to photograph (default /Applications/VJDeck.app)
# --work  scratch folder for media, the app copy and raw captures (kept for reruns)
# --site  a vjdeck.github.io checkout; the finished images are copied to its images/
#
# Everything runs in the background through Accessibility actions on the copy's own
# windows: no mouse, no keystrokes, no focus change. Windows still appear on the main
# display while it runs. See README.md for what each step does and why.
set -euo pipefail

HERE=${0:A:h}
APP_SRC=/Applications/VJDeck.app
WORK=${TMPDIR:-/tmp/}vjdeck-site-shots
SITE=
while (( $# )); do
  case $1 in
    --app) APP_SRC=${2:A}; shift 2 ;;
    --work) WORK=${2:A}; shift 2 ;;
    --site) SITE=${2:A}; shift 2 ;;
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
FILM="$MEDIA/Coffee Run - Blender Open Movie.mp4"
SHADERTOY_URL='https://www.shadertoy.com/embed/mtyGWy?gui=true&t=12&paused=false&muted=true'
YOUTUBE_URL='https://www.youtube.com/watch?v=WhWc3b3KhnY' # Spring, Blender Studio, CC BY, 7:44
OSC_PORT=47999
DEVTOOLS_PORT=47998 # the copy's CEF DevTools (127.0.0.1)
BLACKHOLE='{"device":{"uid":"BlackHole2ch_UID","name":"BlackHole 2ch"}}'

# Window layout in points on the main display. The hero image keeps the places of the first
# seven; the rest stand to the right of them. No window covers another, or it stops drawing.
MO=(40 40 914 540)      # Master Output
D1=(40 592)             # Deck 1 (578x164, or 578x200 with hot cues)
D2=(40 768)             # Deck 2
LY=(630 592 324 340)    # Layers
FX=(966 40 444 457)     # Effects
BC=(966 509 444 148)    # BPM Clock
DB=(966 669 444 263)    # Dashboard "Live"
BR=(1500 40 700 539)    # Web Browser: its page is 16:9, like the film
M1=(1500 600)           # Mini 1
M2=(1500 896)           # Mini 2
TC=(1860 600 312 79)    # Timecode
CL=(1860 700 460 400)   # Cue List
DM=(1860 1110 444 263)  # Dashboard "Mixer"

log() { print -r -- $'\e[36m==>\e[0m' "[${SECONDS}s] $*"; }
ax() { "$BIN/ax" "$@"; }

# ---------------------------------------------------------------- setup

build_tools() {
  mkdir -p "$BIN"
  local src
  for src in ax; do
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
  # In seconds of the film: the wedding, the ferris wheel and the other places it runs through.
  python3 "$HERE/seed-cues.py" "$WAVEFORMS" "$FILM" $(python3 - <<'PY'
length = 184.69
norm = lambda *seconds: ','.join(f'{s / length:.5f}' for s in seconds)
print('--hotcues', norm(6, 14, 22, 28, 36, 72, 124), '--markers', norm(20, 60), '--range', norm(0, 160))
PY
  ) >/dev/null
  local d=(defaults write $BID)
  $d VJDeck.tutorialShown.rateFaderV2 -bool true
  $d NSQuitAlwaysKeepsWindows -bool false
  # Deck 1 fills A; Deck 2 and Mini 1 are layers over it (seed-show.py).
  $d masterOutputBlendMode -int 1 # Crossfade
  $d masterOutputCrossfade -float 0
  $d masterOutputDeckA -int 1
  $d masterOutputDeckB -int 0     # None
  local show=($(python3 "$HERE/seed-show.py" "$SUPPORT" "$FILM"))
  $d masterOutputLayerStack -data $show[1]
  $d DashboardMappings_206 -data $show[2]
  # Both Dashboard windows are open from the start: AppKit frames, from the bottom of the display.
  local screen=$(osascript -e 'tell application "Finder" to get item 4 of (get bounds of window of desktop)')
  $d dashboardWindowState_205 -array -float $DB[1] -float $((screen - DB[2] - DB[4])) -float $DB[3] -float $DB[4]
  $d dashboardWindowState_206 -array -float $DM[1] -float $((screen - DM[2] - DM[4])) -float $DM[3] -float $DM[4]
  $d midiClockOutput -bool false  # no second "VJDeck" MIDI port beside the user's app
  $d webBrowserLastURL -string "$1"
  # Deck audio goes to BlackHole 2ch, so nothing plays out loud, and Auto Sync listens there.
  $d audioOutputDeviceSelection -data "$(print -rn -- $BLACKHOLE | xxd -p | tr -d '\n')"
  $d audioInputDeviceSelection -data "$(print -rn -- $BLACKHOLE | xxd -p | tr -d '\n')"
  # OSC drives what has no Accessibility control: Deck 2's rate fader and Deck 1's volume.
  $d oscEnabled -bool true
  $d oscPort -int $OSC_PORT
  local map='{"action":"%s","inputKind":"osc","channel":255,"noteOrCC":0,"isCC":true,"deviceID":0,"deviceName":"All","oscAddress":"%s","relativeDirection":1}'
  $d OSCMappings_deck1 -data "$(printf "[$map]" "Volume" /shots/deck1/volume | xxd -p | tr -d '\n')"
  $d OSCMappings_deck2 -data "$(printf "[$map]" "Rate Fader" /shots/deck2/rate | xxd -p | tr -d '\n')"
}

# ---------------------------------------------------------------- app control

P=
DECK= # Deck 1's window index at launch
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
  # The Dashboard windows open with Deck 1, so the deck is not always the first window.
  for i in {1..150}; do
    DECK=$(ax axwins $P | awk '/Identifier=VJDeck.deck /{print $1; exit}') || true
    [[ -n $DECK ]] && return
    sleep 0.2
  done
  echo "Deck 1 did not open" >&2; exit 1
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

cgid() { ax cgid $P "$@"; }                 # CGWindowID of the window at x y
shoot() { screencapture -x -o -l "$(cgid $1 $2)" "$RAW/$3.png"; }  # x y name

shoot_all() { # "x y name"...: at the same moment, so a playing film matches across windows
  local w ids=() names=() pids=() i
  for w in "$@"; do
    ids+=($(cgid ${${(s: :)w}[1]} ${${(s: :)w}[2]})) names+=(${${(s: :)w}[3]})
  done
  for i in {1..$#ids}; do screencapture -x -o -l $ids[i] "$RAW/$names[i].png" & pids+=($!); done
  wait $pids
}

place_new() { # window identifier, x y: move the new window of that kind once it is there
  local i line
  for i in {1..100}; do
    for line in "${(@f)$(ax axwins $P)}"; do
      [[ $line == *"Identifier=$1 "* ]] || continue
      [[ $line == *"@${D1[1]},${D1[2]} "* || $line == *"@${M1[1]},${M1[2]} "* ]] && continue
      ax frame $P ${line%% *} $2 $3 0 0 >/dev/null
      return
    done
    sleep 0.05
  done
  echo "no new $1 window" >&2; exit 1
}

open_window() { # menu item, x y w h
  ax menu $P Open "$1" >/dev/null
  ax frame $P "$(ax waitwin $P "$1" 10)" $2 $3 $4 $5 >/dev/null
}

load() { # deck file
  local url="vjdeck://load?deck=$1&file=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$2")"
  open -g -a "$COPY" "$url"
  PLAYING[$1]=0
}

deck() { # deck number -> the window's @x,y, which ax resolves itself
  if [[ $1 == 1 ]]; then print "@${D1[1]},${D1[2]}"; else print "@${D2[1]},${D2[2]}"; fi
}

press() { ax pressf $P "$(deck $1)" "$2" >/dev/null; }  # deck, help/label text

# Whether each deck plays. A hot cue jump starts playback and Play/Pause toggles it, so
# the script knows without watching the clock.
typeset -A PLAYING

hot_cue() { # deck n: jump to hot cue n (it plays), with the hot cue row left as it was
  local d=$(deck $1)
  if ax find $P $d "Hot Cue $2 —" | grep -q AXButton; then
    press $1 "Hot Cue $2 —"
  else
    press $1 "Show 8 hot cue"
    ax pressw $P $d "Hot Cue $2 —" 5 >/dev/null
    press $1 "Hide hot cue"
  fi
  PLAYING[$1]=1
}

pause_deck() { # deck: pause only when playing (the button toggles)
  if [[ ${PLAYING[$1]} == 1 ]]; then press $1 "Play/Pause"; PLAYING[$1]=0; fi
  return 0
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

wait_ready() { ax waitfor $P "$(deck $1)" Ready 90 >/dev/null; }

wait_synced() { # deck window x y: until the Auto Sync glyph turns green
  local i
  for i in {1..100}; do
    shoot $1 $2 sync-poll
    python3 - "$RAW/sync-poll.png" <<'PY' && return 0
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert('RGB')
# The Auto Sync button sits in the transport row, left of the lock and 🔗 buttons.
box = im.crop((846, 258, 930, 318))
green = sum(1 for r, g, b in zip(*[iter(box.tobytes())] * 3) if g > 150 and r < 120 and b < 150)
sys.exit(0 if green > 25 else 1)
PY
    sleep 0.2
  done
  echo "Auto Sync never locked" >&2
  return 1
}

effect_row() { ax pressf $P "@${FX[1]},${FX[2]}" "$1" $2 >/dev/null; }  # help text, row from 0

# ---------------------------------------------------------------- shots

open_windows() {
  ax frame $P $DECK $D1[1] $D1[2] 0 0 >/dev/null
  load 1 "$FILM"
  ax menu $P Open "New Deck" >/dev/null
  place_new VJDeck.deck $D2[1] $D2[2]
  open_window "Web Browser" $BR    # first, so the shader loads meanwhile
  ax menu $P Open "New Mini Deck" >/dev/null
  place_new VJDeck.miniDeck $M1[1] $M1[2]
  ax menu $P Open "New Mini Deck" >/dev/null
  place_new VJDeck.miniDeck $M2[1] $M2[2]
  open_window "Master Output" $MO
  open_window Layers $LY
  open_window Effects $FX
  open_window "BPM Clock" $BC
  open_window Timecode $TC
  open_window "Cue List" $CL
  ax pressx $P "@${FX[1]},${FX[2]}" "●  Master" >/dev/null
}

connect_shader() {
  local br="@${BR[1]},${BR[2]}"
  # A fresh profile sometimes gets Cloudflare's check ("Just a moment...") first; it
  # usually clears by itself, or after a reload.
  if ! ax waitfor $P $br "Embed - Shadertoy" 45 >/dev/null; then
    ax pressf $P $br "Reload" >/dev/null
    ax waitfor $P $br "Embed - Shadertoy" 60 >/dev/null || { echo "Shadertoy never loaded" >&2; return 1; }
  fi
  ax pressx $P $br "Canvas" >/dev/null
  ax pressw $P $br "Connect this tab to Deck 2" 10 >/dev/null
  ax waitfor $P "$(deck 2)" "Shadertoy" 10 >/dev/null
}

shoot_show() {
  local fx="@${FX[1]},${FX[2]}" ly="@${LY[1]},${LY[2]}" row
  log "hero.png: the film, the shader and the titles on Master, with the windows that made it"
  for row in 1 2 3; do effect_row "Show or hide parameters" $row; done
  wait_ready 1
  hot_cue 1 3
  sleep 4.2       # the ferris wheel
  shoot_all "$MO[1] $MO[2] hero-master" "$D1[1] $D1[2] hero-deck1" "$D2[1] $D2[2] hero-deck2" \
    "$LY[1] $LY[2] hero-layers" "$FX[1] $FX[2] hero-effects" "$BC[1] $BC[2] hero-clock" \
    "$DB[1] $DB[2] hero-dashboard"

  log "master-output.png: Master Output and Layers"
  ax frame $P "@${MO[1]},${MO[2]}" $MO[1] $MO[2] 680 460 >/dev/null
  ax frame $P $ly $LY[1] $LY[2] 324 218 >/dev/null
  hot_cue 1 3
  sleep 1.8       # the diner under the wheel
  shoot_all "$MO[1] $MO[2] master" "$LY[1] $LY[2] layers"

  log "effects.png: the same film with and without a chain of effects"
  ax pressx $P $ly OFF >/dev/null
  effect_row "Show or hide parameters" 3
  effect_row "Show or hide parameters" 0
  effect_row "Turn the effect on or off" 0
  ax frame $P $fx $FX[1] $FX[2] 412 454 >/dev/null
  hot_cue 1 3
  sleep 3.4       # the wheel; the angle moves with the beat, so it is the same each time
  shoot_all "$MO[1] $MO[2] effects-master" "$D1[1] $D1[2] effects-deck" "$FX[1] $FX[2] effects"
  pause_deck 1
  effect_row "Turn the effect on or off" 0
  ax pressx $P $ly ON >/dev/null
}

shoot_dashboard() {
  log "dashboard.png: a Dashboard profile in mapping mode, for behind the one of hero.png"
  local dm="@${DM[1]},${DM[2]}"
  ax pressf $P $dm "Input Mapping" >/dev/null
  sleep 0.5
  shoot $DM[1] $DM[2] dashboard-mapping
  ax pressf $P $dm "Input Mapping" >/dev/null
}

shoot_cue_list() {
  log "cue-list.png: the cue list runs the show from 00:00 to 00:26"
  # Both draw their time only while they can be seen, and another app's window may cover the
  # right of the display. They opened last, so they stand before the copy's other windows here.
  local tc=@60,60 cl=@60,150
  ax frame $P "@${TC[1]},${TC[2]}" 60 60 0 0 >/dev/null
  ax frame $P "@${CL[1]},${CL[2]}" 60 150 0 0 >/dev/null
  ax pressf $P $tc "Restart from" >/dev/null
  ax pressf $P $tc "Play/Pause" >/dev/null
  sleep 26
  shoot_all "60 60 timecode" "60 150 cue-list"
  ax pressf $P $tc "Play/Pause" >/dev/null
  PLAYING[1]=1    # by the first cue
  pause_deck 1
  ax frame $P $tc $TC[1] $TC[2] 0 0 >/dev/null
  ax frame $P $cl $CL[1] $CL[2] 0 0 >/dev/null
}

shoot_waveform() {
  log "waveform.png: Deck 1 follows what it hears at +2%, with its hot cues and beats"
  load 2 "$FILM"
  wait_ready 2
  osc /shots/deck1/volume 0     # Deck 1 stays silent, so Auto Sync hears only Deck 2
  osc /shots/deck2/rate 0.6     # +2.0% with the default ±10% fader
  press 1 "Show 8 hot cue"
  ax waitfor $P "$(deck 1)" "Hot Cue 7 —" 5 >/dev/null
  ax frame $P "@${BC[1]},${BC[2]}" $BC[1] $BC[2] 578 148 >/dev/null
  hot_cue 2 5
  hot_cue 1 5
  sleep 1         # Auto Sync needs some of Deck 2's audio to lock onto
  press 1 "Auto Sync"
  wait_synced $D1[1] $D1[2]
  # Auto Sync keeps trimming the rate to hold phase, so the badge wanders around the
  # reference's own rate. Keep a picture only when the badge reads x1.02 right before
  # and right after it.
  local tries ok=0
  for tries in {1..30}; do
    ax waitfor $P $(deck 1) "x1.02" 30 >/dev/null || break
    shoot_all "$D1[1] $D1[2] waveform" "$BC[1] $BC[2] waveform-clock"
    ax find $P $(deck 1) "x1.02" | grep -q 'value=x1\.02' && { ok=1; break; }
  done
  (( ok )) || echo "the rate badge never held x1.02 for a picture" >&2
  press 1 "Auto Sync"
  pause_deck 1; pause_deck 2
  press 1 "Hide hot cue"
  osc /shots/deck2/rate 0.5
  osc /shots/deck1/volume 1
}

shoot_browser() {
  log "web-browser.png: a YouTube video on Deck 1"
  local br="@${BR[1]},${BR[2]}" dt=("$HERE/devtools.py" $DEVTOOLS_PORT)
  python3 $dt shadertoy open "$YOUTUBE_URL"
  ax frame $P $br $BR[1] $BR[2] 960 640 >/dev/null
  dt+=(youtube.com/watch)
  python3 $dt video 60
  python3 $dt seek 140 play    # just before the frame below, so its audio is analyzed by then
  ax pressx $P $br "Video" >/dev/null
  ax pressw $P $br "Connect this tab to Deck 1" 30 >/dev/null
  # The deck shows the waveform once the page's audio has been analyzed.
  ax waitfor $P "$(deck 1)" "Analyzing waveform" 5 >/dev/null || true
  ax gone $P "$(deck 1)" "Analyzing waveform" 120 >/dev/null
  # The girl in close-up, as on the previous site image. YouTube shows its player controls
  # while the mouse is over the player; paused, they stay up. The page's pointer moves
  # over DevTools; the real cursor stays put.
  python3 $dt seek 142.4 pause
  python3 $dt hover '#movie_player' 0.5 0.4
  sleep 2.5       # the controls fade in, the tab's speaker icon goes away
  shoot_all "$BR[1] $BR[2] browser" "$D1[1] $D1[2] browser-deck"
}

# ---------------------------------------------------------------- main

# `SHOTS_LIB=1 source capture.sh` gives the functions alone, to try a step by hand.
[[ -n ${SHOTS_LIB:-} ]] && return 0

mkdir -p "$WORK" "$RAW" "$OUT"
build_tools
"$HERE/fetch-media.sh" "$MEDIA" >/dev/null
make_copy
# A copy left running by an interrupted run would be driven in place of the new one.
for stale in $(pgrep -f "$COPY/Contents/MacOS/VJDeck"); do "$HERE/quit.sh" $stale; done
pkill -f "$HERE/allowmic.sh" || true
# Also after a failed step: quit the copy, drop its defaults. When errexit ends the script,
# zsh runs neither an `always` block nor the EXIT trap, but it does run TRAPZERR first.
TRAPZERR() { print -u2 "failed: $funcfiletrace[1]"; cleanup; }
TRAPINT() { cleanup; return 130; }
trap cleanup EXIT
reset_state "$SHADERTOY_URL"
launch --remote-debugging-port=$DEVTOOLS_PORT
open_windows
connect_shader
shoot_show
shoot_dashboard
shoot_cue_list
shoot_waveform
shoot_browser
cleanup
python3 "$HERE/compose.py" "$RAW" "$OUT"
if [[ -n $SITE ]]; then
  cp "$OUT"/*.png "$SITE/images/"
  log "copied to $SITE/images"
fi
log "done: $OUT"
