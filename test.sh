#!/bin/zsh
# Runs the checks that need no camera or iPad.
set -euo pipefail
cd "${0:A:h}"
mkdir -p build
xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
  Shared/SimRoom.swift Sources/Shadow.swift Sources/Walls.swift Sources/Fit.swift Sources/Ply.swift Sources/Base.swift Shared/Wire.swift Tests/main.swift -o build/check
build/check
