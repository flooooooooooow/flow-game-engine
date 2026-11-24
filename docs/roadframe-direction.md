# Roadframe Engine

Roadframe is the rendering and game engine library in the Flow Driving Stack. Its source folder is
`libraries/game-engine`.

## Direction

Roadframe should become a reusable real-time world and rendering engine. Keep the library independent
of drive input, vehicle state and HUD policy. Expose stable scene, camera, render-target and timing
interfaces so another application can host the same world. Keep the software renderer as the
reference path and Metal as a persistent native backend. Move full-frame work onto the GPU when
measurements show a complete-frame gain, including upload, synchronization and presentation costs.
Retain fixed scenes and stage-level measurements so backend changes have an image and timing check.
Give terrain streaming, road geometry, lighting, effects and post processing separate budgets. Use
those budgets to guide adaptive quality without changing world dimensions.

The next engine steps are to measure the live window path at the target display size, reduce CPU and
GPU synchronization, and report each stage against the 8.33 ms 120 FPS budget. Then profile world
streaming and effects under the same moving camera path. The headless replay is useful for repeatable
render work, while native presentation and host scheduling still need a live app run.

## Source map

| Folder | Responsibility |
| --- | --- |
| `src/world` | Terrain, roads, streaming, object placement, weather, world assembly |
| `src/render` | Triangle rasterizer, material shading, post processing and resolve |
| `src/nature` | Procedural trees, ground detail and environment assets |
| `src/sky` | Sky, clouds, sun and lighting |
| `src/fx` | Camera, scene effects, particles, mirrors, lighting and post effects |
| `src/skid` | Tire marks and skid rendering |
| `native/metal` | Metal raster and presentation backend |

The drive app owns frame orchestration and adapts vehicle state into the engine. Vehicle dynamics
live in `libraries/vehicle-sim`. HUD and car presentation live in `libraries/ui`.

Build the Metal backend from the repository root with `tools/build_metal.sh`. The renderer loads
`build/metal/libdrive_metal.dylib` automatically. Set `FLOW_DRIVE_METAL=off` to select the software
path. See [Metal backend notes](../../docs/metal-renderer.md) for its scope and timings.

## World scale

Roadframe and the vehicle simulation use metres for position and distance, seconds for time and
metres per second for velocity. The main road samples its centreline every 6 m. Asphalt is 8.4 m
wide including its shoulders. The centre marking covers 3.6 m in each 12 m pattern. The sports car
visual is 4.36 m long with a 2.798 m wheelbase. The HUD converts metres per second to kilometres
per hour by multiplying by 3.6.

At 100 km/h, the car travels 27.78 m each second. A road station passes every 0.216 s, or 4.63
stations per second. A centre-marking pattern passes every 0.432 s, or 2.31 patterns per second.
The car moves 6.37 sports-car lengths each second. Generated road vertices and stored arc-length
stations both advance 6 m, within floating point tolerance.
`tests/world/test_scale_calibration.flow` verifies dash length, repeat interval and timing at
100 km/h, asphalt and unpaved road widths, and the sports car wheelbase, track and tyre radius.
`tests/carvis/carvis_test_dims.flow` compares the physics suspension geometry with the rendered
sports car axles and tires. The application does not apply a world-to-vehicle scale conversion. A
The chase camera widens its field of view by up to 6 degrees from 4 to 30 m/s. A wider view makes
road features smaller and reduces their screen-space travel. The 6 degree cue keeps some speed
response while preserving more apparent road motion. At 100 km/h the camera test measures about
67.9 degrees, up from 62.2 degrees near rest. The world and vehicle dimensions stay in metres.

## Current performance evidence

The 120 FPS frame budget is 8.33 ms. `tests/nature/nature_bench_frame.flow` measures the scene
without the live app, HUD, car and sound. On the Apple M4 Max, with 14 renderer workers and 512 x
512 procedural detail, it measured 5.2 to 10.0 ms of raster work at 1440 x 900. At 2880 x 1800,
raster work measured 14.9 to 21.8 ms. View and scene density change the result.

At 720 x 405, a focused renderer benchmark measured 1.54 ms with detail disabled and 8 workers.
At 1440 x 810 with reduced detail, 12 workers measured 5.23 ms. The live app uses up to 12 renderer
workers at every internal resolution, capped at the detected worker count.
These scene measurements do not establish a 120 FPS live driving result.

`FLOW_DRIVE_WORKERS` can cap the drive renderer worker pool from 1 to 14 for a controlled sweep. The
default remains 12, capped by the worker count detected at startup. The drive stage line reports the
active count so runs with different pool sizes can be compared.

The adaptive controller uses a 900 px internal-width floor at stage three and 640 px at its severe
stage-four fallback. Two 1,400-frame headless replays at 2880 x 1800 measured 6.75 and 6.91 ms mean
frame work, with 13.05 and 13.57 ms worst frames. Both means are within the 8.33 ms budget, and
their later sampled rates exceed 120 FPS after adaptive quality settles. The replay reached the
640 x 400 stage-four fallback. It does not include native window presentation, so the live app still
needs a user run to verify its displayed frame rate. Repeat with
`FLOW_DRIVE_REPLAY_120=1 flow record apps/drive/replay.flow --frames 1400 --skip 1500
--out /tmp/drive-replay-120`.
The replay also prints the five largest raw profiler stages from its worst frame after startup.
Stage four now reduces vegetation density to 0.30, pulls its LOD range in to 0.60, and cuts world
draw distance to 600 m. Stage three uses 0.45 density, 0.72 LOD range, and 750 m.

At 720 x 450 internal and 2880 x 1800 output, the moving-road Metal benchmark measured 2.650 ms.
CPU raster on the earlier same-workload run measured 4.704 ms. A fixed wet-night scene, including
world build, FX and upscale, measured a 4.945 ms median with the 16 px wet mask. The effect pass
took a 1.861 ms median, down from 3.597 ms with the former 8 px mask. A 640 x 400 image check
measured 0.205 mean luma difference between 12 px and 16 px wet masks. The same wet-night scene
measured 5.053 ms with 8 workers, 4.945 ms with 12, and 5.201 ms with 14 before the scene-pass
optimization. A full drive-session physics benchmark at the app's 120 Hz cadence measured 0.795 to
1.006 ms per simulated display frame in two runs under host load. These runs include three or four
2.5 ms physics steps. The rendering tests exclude the live HUD, audio and window presentation, so
they do not establish the live 120 FPS target.

The isolated car visualization pass selects LOD 2 below 400 projected internal pixels. Its triangle
raster loop increments edge weights across each row. At 720 x 450, it measured 0.642 ms on Metal
and 0.402 ms on CPU. At 1440 x 900, it measured 4.409 ms on Metal and 4.627 ms on CPU. Both
backends pass the car image checks and the 6 ms high-resolution guard. The `B` profiler exposes car
geometry, binning and shadow queue stages. LOD 1 and LOD 2 silhouettes differ by 1.7 percent.

The scene pass works a row at a time over plain arrays, in loops the C compiler vectorizes. Shadow
map tiles record where casters wrote, so a receiver away from every caster gets no normal and no
lookup, and the map clear touches only the tiles the last frame wrote. On a clear day only pixels
under a caster tile are shaded. At 1210 x 694 with 12 workers the pass fell from 2.02 ms to 0.47 ms
by day and from 2.68 ms to 1.52 ms on a clear night with headlights. `docs/realism-fx.md` has the
table and `tests/fx/fx_bench_scene.flow` reproduces it. The haze composite is unchanged.

Metal rasterizes the scene, applies terrain detail and scales the output. The renderer still reads
colour and depth back before CPU overlays and later frame work. The next step is to profile that
synchronization boundary and move more frame composition onto GPU targets where it removes a
measured copy or wait. The presenter now uses the upscaler's resolved shared RGB buffer directly
when available, avoiding another full-frame base copy. The `B` flow panel exposes this as
`PRESENT UPLOAD`, including dirty-rectangle overlay updates. The same panel separates wet-effect
preparation from the per-pixel scene pass and displays car geometry, binning and shadow queue costs.

## Direction

Roadframe is moving toward a measured, backend-driven world renderer. The work is organized around
these decisions:

1. Keep world and vehicle dimensions in SI units. Add cross-library calibration checks when either
   road geometry, vehicle scale or the camera changes.
2. Keep the renderer stages visible in the `B` frame pipeline. Benchmark moving scenes at fixed
   internal and output resolutions before changing quality defaults.
3. Keep frame data GPU resident across raster, detail, post and presentation where possible. Move
   pixel work to Metal when measurements show a net gain. Keep the software renderer as the
   reference path and fallback.
4. Budget terrain, objects, road detail, lighting and effects separately. Let adaptive quality
   reduce the stage that misses its budget, with stable transitions between quality levels.
5. Keep engine code independent of drive controls and vehicle session state. The drive app remains
   the composition layer.

Road station timing, sports car geometry and the speed field of view now have headless checks. The
next milestones are to profile and reduce the remaining Metal readback cost, then measure the full
frame budget in the native app. The 120 FPS target needs a live run because fixed scene benchmarks
do not include window presentation or the complete app frame.

For ownership and dependency rules, see [the architecture guide](../../docs/architecture.md). For
the rendering plan and current measurements, see [the Roadframe engine notes](../../docs/roadframe-engine.md).
