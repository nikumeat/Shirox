#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc Shirox/Views/Player/NCO{Client,Match,Store,Timeline,Archive,Boost,Features,Placement}.swift NCO/Compare.swift -o build/nco-compare
build/nco-compare
