#!/bin/zsh
# Checks that everything pocketcam needs is on this Mac and says how to fix what is missing.
#   ./check.sh            everything
#   ./check.sh camera     only what the camera needs
#   ./check.sh mic        only what the microphone needs
# Exit code 0 when all checked parts are ready, 1 otherwise.
set -uo pipefail
what="${1:-both}"
here="${0:A:h}"
missing=0

ok()   { print "  ✓ $1" }
fail() { print "  ✗ $1"; print "    → $2"; missing=1 }

print "pocketcam check"

# macOS 14 or newer (camera extensions with a sink stream, current AVFoundation).
major="$(sw_vers -productVersion | cut -d. -f1)"
if (( major >= 14 )); then ok "macOS $(sw_vers -productVersion)"
else fail "macOS $(sw_vers -productVersion) is too old" "pocketcam needs macOS 14 or newer"; fi

# Swift compiler for the three small Mac tools.
if command -v swiftc >/dev/null 2>&1; then ok "Swift compiler"
else fail "Swift compiler not found" "install Xcode or run: xcode-select --install"; fi

if [[ $what == both || $what == camera ]]; then
  # A CMIO camera extension with a sink stream: SinkCam, installed and allowed.
  ext="$(systemextensionsctl list 2>/dev/null | grep -i 'sinkcam' || true)"
  if [[ $ext == *"activated enabled"* ]]; then ok "camera extension SinkCam is installed and allowed"
  elif [[ -n $ext ]]; then fail "SinkCam is installed but not allowed yet" "System Settings → General → Login Items & Extensions → Camera Extensions: turn SinkCam on"
  else fail "no camera extension (SinkCam) on this Mac" "build and install SinkCam, see “2. The virtual camera” in README.md"; fi
fi

if [[ $what == both || $what == mic ]]; then
  # A loopback audio device the microphone bridge plays into.
  audio="$(system_profiler SPAudioDataType 2>/dev/null)"
  if [[ $audio == *"Pocketcam Mic"* ]]; then ok "virtual microphone Pocketcam Mic"
  elif [[ $audio == *"BlackHole"* ]]; then ok "virtual microphone BlackHole (start with: bin/mic-bridge --device \"BlackHole\")"
  else fail "no virtual microphone (Pocketcam Mic or BlackHole)" "run ./install-mic.sh, see “3. The virtual microphone” in README.md"; fi
fi

# The Mac tools, when this runs from the repository.
if [[ -d $here/mac ]]; then
  if [[ -x $here/bin/camera-bridge && -x $here/bin/mic-bridge && -x $here/bin/mirror ]]; then ok "Mac tools built in bin/"
  else print "  · Mac tools not built yet, ./start.sh builds them"; fi
fi

if (( missing )); then print "\nSomething is missing. Fix the lines marked ✗ and run ./check.sh again."; exit 1; fi
print "\nReady. Run ./start.sh and tap Start in Pocketcam on the iPhone."
