#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build/metal
flow_runtime_dir=${FLOW_RUNTIME_DIR:-../flow/runtime}
metal_output=$(mktemp build/metal/libdrive_metal.XXXXXX)
trap 'rm -f "$metal_output"' EXIT HUP INT TERM
xcrun clang -O3 -fobjc-arc -dynamiclib -I "$flow_runtime_dir" libraries/game-engine/native/metal/raster.m \
  -framework Metal -framework Foundation -framework QuartzCore -framework CoreGraphics \
  -install_name @rpath/libdrive_metal.dylib \
  -o "$metal_output"
mv "$metal_output" build/metal/libdrive_metal.dylib
printf '%s\n' 'Built build/metal/libdrive_metal.dylib. Drive loads it automatically from the repository root.'
