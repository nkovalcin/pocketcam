#!/bin/zsh
# Starts the camera and the microphone bridge together. Ctrl-C stops both.
#   ./start.sh                      both
#   ./start.sh camera | mic         only one
set -euo pipefail
cd "${0:A:h}"
[[ -x bin/camera-bridge && -x bin/mic-bridge ]] || ./build.sh

what="${1:-both}"
# Stop early with a clear message when the camera extension or the virtual microphone is missing.
./check.sh "$what" >/dev/null || { ./check.sh "$what"; exit 1 }

pids=()
trap 'kill $pids 2>/dev/null; exit 0' INT TERM
[[ $what == both || $what == camera ]] && { bin/camera-bridge "${@:2}" & pids+=($!) }
[[ $what == both || $what == mic ]] && { bin/mic-bridge & pids+=($!) }
(( ${#pids} )) || { print "usage: ./start.sh [both|camera|mic]"; exit 1 }
print "running. Tap Start in Pocketcam on the iPhone. Ctrl-C stops."
wait
