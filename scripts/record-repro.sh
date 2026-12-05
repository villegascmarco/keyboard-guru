#!/bin/zsh
# Record the screen while running a trigger command, then extract PNG frames to inspect.
# Uses only built-in macOS tools (screencapture + AVFoundation). The app running this
# script needs Screen Recording permission (System Settings > Privacy & Security).
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/record-repro.sh [options] [-- trigger command...]

Starts a screen recording, waits a moment, runs the trigger command (if any),
waits for the recording to end, then extracts frames.

Options:
  -d N    display to record (1 = main; default 1)
  -s N    recording length in seconds (default 4)
  -f N    frames per second to extract (default 10)
  -w N    max frame width in px (default 1280)
  -l N    lead-in seconds before the trigger runs (default 0.7)
  -o DIR  output directory (default: $TMPDIR/keyboard-guru-repro/<timestamp>)
  -h      show this help

Output: DIR/recording.mov, DIR/frames/frame_<index>_t<seconds>.png, and
DIR/log.txt (lines appended to ~/Library/Logs/KeyboardGuru.log during the recording).

Examples:
  scripts/record-repro.sh -s 3 -- osascript -e 'tell app "System Events" to key code 124 using {control down, option down}'
  scripts/record-repro.sh -d 2 -s 5 -f 20
EOF
}

display=1 seconds=4 fps=10 width=1280 leadin=0.7 outdir=""
while getopts "d:s:f:w:l:o:h" opt; do
  case $opt in
    d) display=$OPTARG ;;
    s) seconds=$OPTARG ;;
    f) fps=$OPTARG ;;
    w) width=$OPTARG ;;
    l) leadin=$OPTARG ;;
    o) outdir=$OPTARG ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[[ ${1:-} == "--" ]] && shift

script_dir=${0:A:h}
outdir=${outdir:-${TMPDIR%/}/keyboard-guru-repro/$(date +%Y%m%d-%H%M%S)}
mkdir -p "$outdir"
video="$outdir/recording.mov"
applog="$HOME/Library/Logs/KeyboardGuru.log"
log_start=$( [[ -f $applog ]] && wc -c < "$applog" | tr -d ' ' || echo 0 )

screencapture -x -v -V "$seconds" -D "$display" "$video" &
rec_pid=$!
sleep "$leadin"

trigger_status=0
if (( $# > 0 )); then
  echo "trigger: $*"
  "$@" || trigger_status=$?
fi

wait $rec_pid || { echo "screencapture failed (Screen Recording permission?)" >&2; exit 1; }
[[ -s $video ]] || { echo "no video written: $video" >&2; exit 1; }

if [[ -f $applog ]]; then
  tail -c +$((log_start + 1)) "$applog" > "$outdir/log.txt" || true
fi

swift -suppress-warnings "$script_dir/extract-frames.swift" "$video" "$outdir/frames" "$fps" "$width"
echo "video:  $video"
echo "frames: $outdir/frames"
[[ -f $outdir/log.txt ]] && echo "log:    $outdir/log.txt ($(wc -l < "$outdir/log.txt" | tr -d ' ') lines)"
(( trigger_status == 0 )) || echo "warning: trigger exited with $trigger_status" >&2
