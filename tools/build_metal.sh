#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build/metal
# The stack repository keeps the sources under libraries/. The flow-game-engine package has them at its root,
# and the car shader of flow-drive-ui then comes from flow_packages.
metal_src=libraries/game-engine/native/metal
[ -d "$metal_src" ] || metal_src=native/metal
car_shader=libraries/ui/native/metal/car.metal
[ -f "$car_shader" ] || car_shader=flow_packages/flow-drive-ui/native/metal/car.metal
[ -f "$car_shader" ] || car_shader=native/metal/car.metal
flow_runtime_dir=${FLOW_RUNTIME_DIR:-../flow/runtime}
metal_output=$(mktemp build/metal/libdrive_metal.XXXXXX)
trap 'rm -f "$metal_output"' EXIT HUP INT TERM
# The scene and post kernels are written as Metal source files. Turn each into a C string for raster.m.
shader_header() {
    printf '%s\n' "static const char *$2 ="
    sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/^/"/' -e 's/$/\\n"/' "$metal_src/$1"
    printf '%s\n' ';'
}
shader_header scene.metal sceneShader > build/metal/scene_shader.h
shader_header post.metal postShader > build/metal/post_shader.h
shader_header sky.metal skyShader > build/metal/sky_shader.h
shader_header shade.metal shadeShader > build/metal/shade_shader.h
# The car pass of the UI library is an overlay shader that the app hands to the backend at run time.
if [ -f "$car_shader" ]; then cp "$car_shader" build/metal/car.metal; fi
xcrun clang -O3 -fobjc-arc -dynamiclib -I "$flow_runtime_dir" -I build/metal "$metal_src/raster.m" \
  -framework Metal -framework Foundation -framework QuartzCore -framework CoreGraphics \
  -install_name @rpath/libdrive_metal.dylib \
  -o "$metal_output"
mv "$metal_output" build/metal/libdrive_metal.dylib
printf '%s\n' 'Built build/metal/libdrive_metal.dylib. Programs run from this folder load it.'
