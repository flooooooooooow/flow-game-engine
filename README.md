# Roadframe

A procedural 16 km driving world with a tiled CPU renderer, an optional Metal backend, sky, weather and screen effects, written in Flow.

**Status.** Version 0.1.2. The renderer and effects are checked by image tests on fixed scenes, on the CPU path and on Metal. Timings come from headless benchmarks. The live window path has been measured less than the headless one. macOS is the only platform the Metal backend supports.

## Install

The repository is `flooooooooooow/flow-game-engine`. Add these lines to the `flow.toml` of your program:

```toml
[paths]
physics = "flow_packages/flow-physics/src/physics"
softbody = "flow_packages/flow-physics/src/softbody"
structure = "flow_packages/flow-physics/src/structure"
deform = "flow_packages/flow-physics/src/deform"
vehicle = "flow_packages/flow-vehicle-sim/src/vehicle"
engine = "flow_packages/flow-vehicle-sim/src/engine"
aero = "flow_packages/flow-vehicle-sim/src/aero"
electric = "flow_packages/flow-vehicle-sim/src/electric"
thermal = "flow_packages/flow-vehicle-sim/src/thermal"
friction = "flow_packages/flow-vehicle-sim/src/friction"
audio = "flow_packages/flow-vehicle-sim/src/audio"
herbie = "flow_packages/flow-vehicle-sim/third_party/herbie/src"
world = "flow_packages/flow-game-engine/src/world"
render = "flow_packages/flow-game-engine/src/render"
nature = "flow_packages/flow-game-engine/src/nature"
sky = "flow_packages/flow-game-engine/src/sky"
fx = "flow_packages/flow-game-engine/src/fx"
skid = "flow_packages/flow-game-engine/src/skid"

[dependencies]
flow-physics = { git = "https://github.com/flooooooooooow/flow-physics", tag = "v0.1.2" }
flow-vehicle-sim = { git = "https://github.com/flooooooooooow/flow-vehicle-sim", tag = "v0.1.2" }
flow-game-engine = { git = "https://github.com/flooooooooooow/flow-game-engine", tag = "v0.1.2" }
```

Then run `flow pkg install`. For the Metal backend run `tools/build_metal.sh` once. Without it the renderer uses the CPU path.

## Use

`examples/world/hello_world.flow`:

```flow
# The ground of the 16 km world along a line, the road network, and the road wetness in rain.
#   flow run examples/world/hello_world.flow

import world.terrain { wtInit, wtHeight }
import world.road { wrRoadCount }
import world.weather { wwSet, wwWetness, WW_RAIN }

function main() -> i32 {
    wtInit()
    println("roads:", wrRoadCount())
    for k in 0 to 5 {
        let x: f64 = 500.0 * (k as f64)
        println("ground height at x =", x, "m:", wtHeight(x, 0.0), "m")
    }
    wwSet(WW_RAIN, true)
    println("road wetness in rain:", wwWetness())
    return 0
}
```

```
roads: 4
ground height at x = 0.000000 m: 16.060856 m
ground height at x = 2000.000000 m: 33.204550 m
road wetness in rain: 0.650000
```

## Modules

| Root | Owns | Modules | Lines |
|---|---|---|---|
| `world` | Terrain, roads, chunk streaming, object placement, weather, atmosphere, the surface under a point, scene assembly | 14 | 4613 |
| `render` | The triangle rasteriser, material shading, fog, resolve, and the bridge to the Metal backend in `native/metal` | 1 | 3684 |
| `nature` | Procedural trees, rocks, road furniture and houses. Trees are grown by a port of the EZ-Tree skeleton generator (MIT, `third_party/ez-tree`). Nothing is loaded from a file | 2 | 1989 |
| `sky` | Sun and moon from latitude and time, a clear sky model, clouds, stars, the light on the ground | 1 | 822 |
| `fx` | Cast shadows, lights, wet roads, haze, particles, cockpit and mirrors, the post pass | 4 | 7029 |
| `skid` | Recording tire marks and turning them into quads for a view | 4 | 762 |

## Depends on

| Package | Why |
|---|---|
| `flow-vehicle-sim` | `skid` reads the surface table and two helpers of `friction` (`fric_surface`, `fric_smoothstep`, `fric_clamp`) |
| `flow-physics` | A dependency of `flow-vehicle-sim`. Roadframe imports nothing from it |

## Test

```sh
tools/run_world_tests.sh      # terrain, roads, streaming, weather: 15 programs
tools/run_fx_tests.sh         # effects: 10 tests and 5 benchmarks
tools/run_nature_tests.sh     # trees, rocks, houses: 8 programs
tools/run_fx_tests.sh scene   # cost of the scene pass alone, with a pixel hash per state
```

38 programs. `fx_test_light` fails on its check of the optional Metal haze path (21 field values differ, limit 8). That path is off by default.

## Measured

Scene pass (shadows, lights, wet ground, snow) at 1210 x 694, fastest of 40 frames, Apple M4 Max, 12 threads, 24 November 2026, machine under load (load average 16 to 100). Command: `tools/run_fx_tests.sh scene`.

| State | ms per frame |
|---|---|
| day, car shadows to 24 m | 0.47 |
| night, headlamps and moon | 1.52 |
| night rain, wet roads and reflections | 3.02 |

## Limits

- Object shadows are boxes and cones. Leaves cast no dappled light.
- Wet roads are found from 16 pixel tiles, so the edge of a puddle is as coarse as a tile.
- Lamp and window light casts no shadows.
- With Metal the scene pass runs on the GPU before the readback. Wet ground, the terrain shadow ring and the pixels the CPU draws afterwards (water) still go through the CPU pass.
- With Metal the bloom chain, the post composite, the antialias and the scale run on the GPU as the last step. The exposure measurement stays on the CPU.
- With Metal the sky is painted on the GPU before the readback.
- With Metal the shade triangles and the overlay (the car pass of `flow-drive-ui`) are drawn on the GPU before the readback. `rr_metal_overlay_shader` takes the overlay as Metal source.
- The water runs on the CPU after the colour and depth are read back.
- The Metal backend is macOS only. `tools/build_metal.sh` builds it from `native/metal` into `build/metal`, and needs the runtime headers of the Flow toolchain (`FLOW_RUNTIME_DIR`). Without it the renderer runs on the CPU.
- Run to run, a few pixels vary at 12 threads under load.
- The headless recorder draws the sky black in part or in full. The cause is not known.

## Documents

- [Roadframe engine notes](docs/roadframe-engine.md): source map, scale checks, benchmarks.
- [Direction](docs/roadframe-direction.md): where the engine is going and the measurements behind it.
- [World and rendering](docs/world-and-rendering.md), [world interface](docs/world-interface.md), [world API](docs/api-world.md).
- [Nature](docs/nature.md): the procedural trees, rocks and houses.
- [Realism effects](docs/realism-fx.md): every effect, its parameters, tests and cost.
- [Skid marks](docs/skid-marks.md) and the [Metal renderer](docs/metal-renderer.md).

## Licence

MIT. See `LICENSE`.
