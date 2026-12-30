set -eu
mkdir -p build
clang -mmacosx-version-min=14.0 -fobjc-arc -O2 -c src/DesktopBridge.m -o build/DesktopBridge.o
