#!/bin/zsh
# Builds the three Mac tools into ./bin. Needs macOS 14 and the Xcode command line tools.
set -euo pipefail
cd "${0:A:h}"
mkdir -p bin
target="$(uname -m)-apple-macos14.0"
plist=(-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker mac/Info.plist)

for tool in camera-bridge mic-bridge mirror; do
  print "building bin/$tool"
  xcrun swiftc -O -target "$target" "${plist[@]}" "mac/$tool.swift" -o "bin/$tool"
  codesign --force --sign - "bin/$tool" 2>/dev/null
done
print "done: bin/camera-bridge, bin/mic-bridge, bin/mirror"
