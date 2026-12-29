#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc Shirox/Views/Player/NCO{Client,Match,Programs,Store,Timeline}.swift NCO/Tests.swift -o build/nco-tests
build/nco-tests
if [[ "${1:-}" == live ]]; then
    swiftc Shirox/Views/Player/NCO{Client,Match,Store}.swift NCO/Live.swift -o build/nco-live
    build/nco-live
fi
