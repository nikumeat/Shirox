#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc Shirox/Views/Player/NCO{Client,Match,Programs,Store,Timeline,Archive,Boost,Features}.swift NCO/Tests.swift -o build/nco-tests
build/nco-tests
if [[ "${1:-}" == live ]]; then
    swiftc Shirox/Views/Player/NCO{Client,Match,Store,Archive,Boost,Features}.swift NCO/BoostLive.swift -o build/nco-live
    build/nco-live
fi
