#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
bash qa/buildbridge.sh
for kind in Physical Edges; do
  swiftc -import-objc-header src/DesktopBridge.h build/DesktopBridge.o src/Desktops.swift src/{Engine,Sessions,SpaceShortcut}.swift "qa/$kind.swift" -o "qa/$kind"
  "qa/$kind"
done
