#!/bin/zsh
# Downloads the film used in the site screenshots into <dir>.
# Usage: fetch-media.sh <dir>
#
# Coffee Run (Blender Studio, CC BY) from YouTube, cropped from 2.39:1 to 16:9 so it fills
# Master Output. Its colors change with every scene and VJDeck finds a clear 140.5 BPM in it.
set -euo pipefail
dir=${1:?usage: fetch-media.sh <dir>}
film="Coffee Run - Blender Open Movie.mp4"
mkdir -p "$dir"
cd "$dir"
if [[ ! -s $film ]]; then
  # The app's bundled yt-dlp is newer than most system copies. YouTube now hands out
  # only storyboards to the default clients, so use the app's own Deno runtime and
  # player client (WebBrowserWaveformService+YTDLP.swift).
  ytdlp=/Applications/VJDeck.app/Contents/Resources/yt-dlp/yt-dlp_macos
  deno=/Applications/VJDeck.app/Contents/Helpers/deno
  [[ -x $ytdlp ]] || ytdlp=yt-dlp
  "$ytdlp" --no-warnings --ffmpeg-location "$(dirname "$(command -v ffmpeg)")" \
    --js-runtimes "deno:$deno" --extractor-args 'youtube:player_client=visionos;skip=hls' \
    -f 'bv*[height<=1080][vcodec^=avc1]+ba[ext=m4a]' --merge-output-format mp4 \
    --http-chunk-size 10M -o "full.%(ext)s" "https://www.youtube.com/watch?v=PVGeM40dABA"
  ffmpeg -nostdin -v error -y -i full.mp4 -vf "crop=trunc(ih*8/9)*2:ih,scale=1920:1080:flags=lanczos,setsar=1" \
    -c:v libx264 -preset fast -crf 17 -pix_fmt yuv420p -c:a copy -movflags +faststart film.part.mp4
  mv film.part.mp4 "$film"
  rm -f full.mp4
fi
ls -1 "$dir"
