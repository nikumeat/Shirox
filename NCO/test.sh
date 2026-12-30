#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc Shirox/Views/Player/NCO{Client,Match,Programs,Store,Timeline,Archive,Boost,Features,Placement,PC}.swift NCO/Tests.swift -o build/nco-tests
build/nco-tests
if [[ "$(uname -s)" == Darwin ]]; then
    swiftc -O Shirox/Views/Player/NCOPiPBlender.swift NCO/PixelTests.swift -o build/nco-pixels
    /usr/bin/time -l build/nco-pixels
fi
if [[ "${1:-}" == live ]]; then
    swiftc Shirox/Views/Player/NCO{Client,Match,Store,Archive,Boost,Features,Placement}.swift NCO/BoostLive.swift -o build/nco-live
    build/nco-live
fi
