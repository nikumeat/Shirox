#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
compare=()
if [[ "$(uname -s)" == Darwin ]] && git cat-file -e 5436322871eb7c76c9103f669250df68a4864035:Shirox/Views/Player/NCOPC.swift 2>/dev/null; then
    # Extract just the v7 scheduler for the same layout engine and test inputs.
    git show 5436322871eb7c76c9103f669250df68a4864035:Shirox/Views/Player/NCOPC.swift |
        sed -n '/^#if os(iOS)/,$p' |
        sed -e 's/#if os(iOS)/#if os(macOS)/' -e 's/import UIKit/import Foundation; import CoreGraphics/' -e 's/NCOPCScene/V7PCScene/g' > build/V7.swift
    compare=(-D NCO_COMPARE_V7 build/V7.swift)
fi
swiftc -O -D NCO_TEST ${compare[@]+"${compare[@]}"} Shirox/Views/Player/NCO{Client,Match,Programs,Store,Timeline,Archive,Boost,Features,Placement,PC,Performance,PCStream,PiPBlender}.swift NCO/{StreamTests,Tests}.swift -o build/nco-tests
build/nco-tests
if [[ "$(uname -s)" == Darwin ]]; then
    swiftc -O Shirox/Views/Player/NCOPiPBlender.swift NCO/PixelTests.swift -o build/nco-pixels
    /usr/bin/time -l build/nco-pixels
fi
if [[ "${1:-}" == live ]]; then
    swiftc Shirox/Views/Player/NCO{Client,Match,Store,Archive,Boost,Features,Placement}.swift NCO/BoostLive.swift -o build/nco-live
    build/nco-live
fi
