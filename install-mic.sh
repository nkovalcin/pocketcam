#!/bin/zsh
# Builds BlackHole (https://github.com/ExistentialAudio/BlackHole, GPL-3.0) from its
# own source under the name "Pocketcam Mic" and installs it as an audio driver.
#
# Why a build and not a rename: the device name is compiled into the driver, Core
# Audio cannot rename it. BlackHole documents these build flags for exactly this.
# Nothing from BlackHole is stored in this repository.
#
#   ./install-mic.sh               asks for your password once (the driver goes to /Library)
#   ./install-mic.sh --uninstall
set -euo pipefail

name="Pocketcam Mic"
bundle_id="pocketcam.audio.mic"
dst="/Library/Audio/Plug-Ins/HAL/$name.driver"

restart_core_audio() {
  sudo launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null \
    || sudo kill "$(pgrep -x coreaudiod)"
}

if [[ "${1:-}" == "--uninstall" ]]; then
  sudo rm -rf "$dst"
  restart_core_audio
  print "removed $name"
  exit 0
fi

src="$(mktemp -d)/BlackHole"
print "downloading BlackHole source"
git clone --quiet --depth 1 https://github.com/ExistentialAudio/BlackHole.git "$src"

print "building \"$name\""
xcodebuild -project "$src/BlackHole.xcodeproj" -scheme BlackHole -configuration Release \
  -derivedDataPath "$src/build" \
  PRODUCT_BUNDLE_IDENTIFIER="$bundle_id" \
  CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" \
  GCC_PREPROCESSOR_DEFINITIONS='$GCC_PREPROCESSOR_DEFINITIONS kDriver_Name=\"Pocketcam\" kPlugIn_BundleID=\"pocketcam.audio.mic\" kDevice_Name=\"Pocketcam\ Mic\" kHas_Driver_Name_Format=false' \
  build >/dev/null

built="$src/build/Build/Products/Release/BlackHole.driver"
[[ -d "$built" ]] || { print "build failed"; exit 1; }

print "installing into /Library/Audio/Plug-Ins/HAL"
sudo rm -rf "$dst"
sudo cp -R "$built" "$dst"
sudo chown -R root:wheel "$dst"
restart_core_audio
sleep 2

if system_profiler SPAudioDataType 2>/dev/null | grep -q "$name"; then
  print "done: \"$name\" is installed"
else
  print "installed, but macOS does not list it yet. Log out and in, or restart."
fi
