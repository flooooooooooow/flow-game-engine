# Roadframe Engine

Roadframe is the rendering and game engine library for the Flow Driving Stack. Its code lives in
`libraries/game-engine`. The directory map and subsystem ownership are in
[`libraries/game-engine/README.md`](../libraries/game-engine/README.md).

Roadframe's direction is a reusable real-time world and rendering engine with stable scene,
camera, render-target and profiling interfaces. The software path remains the image reference. The
Metal backend should keep frame data resident on the GPU and earn each change through complete-frame
timings. Terrain, roads, lighting and effects should have separate budgets. The 120 FPS target means
8.33 ms for the whole native frame, including presentation. The current headless replay measures
render work and gives a repeatable camera path. It cannot establish native presentation performance.

## Role in the application

Roadframe builds the world and renders it. The vehicle simulation advances the car in SI units. The
UI library draws the HUD and car presentation. `apps/drive` connects those libraries, owns input,
camera orchestration and frame pacing, and presents the finished image.

The engine source is split by responsibility:

- `src/world` builds terrain, roads, objects, weather and streamed scene data.
- `src/render` owns rasterization, material detail, post processing and resolve.
- `src/nature` and `src/sky` build procedural environment assets and lighting.
- `src/fx` owns camera behavior, scene effects, particles, mirrors and post effects.
- `src/skid` draws tire marks.
- `native/metal` contains the Metal implementation used by the native renderer.

The implementation and folder names remain stable while Roadframe gives the engine a name for
profiling, design notes and parallel work.

## Scale calibration

Road and vehicle positions use metres. Time is seconds. Vehicle velocity is metres per second. The
HUD converts speed to km/h with a factor of 3.6.

Road 0 stores centreline samples every 6 m. Asphalt is 8.4 m wide, including its shoulders. Its
centre marking paints one 3.6 m segment in each 12 m pattern. The sports car visual is 4.36 m long
with a 2.798 m wheelbase. At 100 km/h, the car travels 27.78 m each second. A road sample passes
every 0.216 s, a marking pattern every 0.432 s, and the car moves one body length every 0.157 s.
Those values come from the shared metre and second scale in `world.road`, `world.scene`, and the
vehicle state.

The generated road network stores each station at a six metre arc-length increment. Adjacent world
vertices also remain six metres apart, within floating point tolerance. At 100 km/h, that gives
4.63 station passes each second and 2.31 centre-marking patterns each second. The car moves 27.78 m
per second, or 6.37 sports-car lengths. These are the calibration values to compare against visible
motion while driving.

Roadframe widens chase-camera field of view by up to 6 degrees between 4 and 30 m/s. That changes
the apparent scale of the road and car while preserving their metre dimensions. If the speedometer
and motion still feel out of step, check camera mode, display refresh pacing and actual distance
travelled over a timed interval before changing road or vehicle scale. `tests/fx/fx_test_cockpit.flow`
checks the speed cue at 100 km/h and 198 km/h.

`tests/world/test_scale_calibration.flow` checks road station spacing, dash length and pass timing.
`tests/carvis/carvis_test_dims.flow` checks that the sports car's rendered axles and tires match the
vehicle suspension geometry. The scale test also checks the asphalt and unpaved road widths against
the vehicle library's measured wheelbase, track and tyre radius. Together these checks cover the
shared world, vehicle and visual scale. The frame has no global world-to-car multiplier. Perceived
speed depends on camera projection, visible road features and real-time pacing.

The live simulation uses 2.5 ms fixed steps. The pacing accumulator runs up to 12 steps per frame,
so it can advance at most 30 ms of simulation in one frame. At 35 FPS, the 28.6 ms frame time fits
inside that limit. A sustained rate below 33 FPS can exceed it and drop simulation steps. The
speedometer reports simulated speed, so dropped steps make the car cover less world distance per
wall-clock second. The pacing filter now uses a five-frame median to follow sustained slow frame
times while filtering single-frame spikes. Frames over 100 ms remain classified as stalls.
`tests/world/test_pacing_slow_fps.flow` advances 8.547 seconds of simulation during 8.571 seconds
of steady 35 FPS input, with zero dropped steps. It also checks that a long stall does not reset
the pacing baseline.

## Performance target and evidence

The live target is 120 frames per second, or 8.33 ms for a complete frame. Rendering is only one
part of that budget. Simulation, world streaming, scene setup, HUD, sound, presentation and frame
pacing also use time.

The current measurements are useful for locating work, but they do not prove the live target:

| Measurement | Result | Scope |
| --- | ---: | --- |
| 1440 x 900 raster stage | 5.2 to 10.0 ms | Four views, 14 workers, moving world benchmark |
| 2880 x 1800 raster stage | 14.9 to 21.8 ms | Same benchmark and views |
| 720 x 405, detail off, 8 workers | 1.54 ms | Focused scene renderer benchmark |
| 1440 x 810, reduced detail, 12 workers | 5.23 ms | Focused scene renderer benchmark |
| 720 x 450 internal, 2880 x 1800 output, Metal | 2.517 ms | 12 workers, moving road, terrain detail and upscale on GPU |
| Same scene, CPU raster | 4.704 ms | Metal upscale retained, raster and material detail on CPU |
| Adaptive tier scene, wet night, Metal | 4.945 ms | Median of three runs at 720 x 450 internal, 2880 x 1800 output, 12 workers, 16 px wet mask |
| Scene effects within that frame | 1.861 ms | Median: 0.660 ms preparation, 1.201 ms per-pixel pass |
| Same scene with the former 8 px wet mask | 7.017 ms | 1.818 ms preparation, 1.778 ms per-pixel pass |
| Full drive-session physics | 0.795 to 1.006 ms per simulated frame | 120 Hz cadence, 3 or 4 steps at 2.5 ms; two runs under host load |

The latest 720 x 450 Metal adaptive benchmark measured 5.553 ms per frame. Raster draw was
1.959 ms, scene-effect preparation was 0.703 ms, and the scene pixel pass was 1.284 ms. The
benchmark used a moving wet-night scene with four lights, 12 workers and a 2880 x 1800 output.
It ran after stopping the interactive app, so both workloads did not compete for the GPU.

The scene pass now composites light haze through the quarter-resolution active-cell mask. It
checks a one-cell halo around each 4 x 4 output block, then skips the block when its bilinear
sample footprint contains no haze. The Metal raster records water triangle IDs as it emits them,
so the CPU water pass no longer scans every triangle record after each Metal draw. The adaptive
controller uses wider hysteresis before changing internal resolution. This avoids resolution
drops caused by short frame-time spikes.

At 1200 x 689 internal resolution, the interleaved 16-row and 32-row scene-band sweep measured
10.358 ms and 10.627 ms per frame. The scene pixel pass measured 2.712 ms with 16-row bands and
2.948 ms with 32-row bands. The app keeps 16-row bands. This wet-night benchmark includes
particles and upscale, so it is a controlled comparison rather than a prediction of driving FPS.

The latest focused Metal raster run measured 2.650 ms at this internal and output size. It used
the moving-road scene with material detail and GPU upscale. Before the scene-pass optimization, a
three-run worker sweep measured a 5.053 ms median with 8 workers, 4.945 ms with 12, and 5.201 ms
with 14. That is the prior baseline. The wet-night workload includes scene effects, particles and
post processing. These workloads overlap in scope and should not be added together. Repeat the
worker comparison with `FLOW_BENCH_WORKERS=8`, `12` or `14` when the scene or hardware changes.
The adaptive benchmark accepts `FLOW_BENCH_WIDTH` and `FLOW_BENCH_HEIGHT` for internal-resolution
sweeps while keeping the 2880 x 1800 output fixed. Set `FLOW_BENCH_SWEEP=1` to interleave 8, 12
and 14 workers in one process. `FLOW_BENCH_SCENE_BAND` selects 8, 16 or 32 rows per scene task.

After the wet scene pass was optimized, the adaptive benchmark measured 5.198 ms with 8 workers,
5.187 and 5.226 ms with 12 workers, and 4.969 and 5.163 ms with 14 workers. The two 14-worker
runs average 5.066 ms. The two 12-worker runs average 5.206 ms. The app uses 12 workers at every
internal resolution, capped at the detected count. This interleaved 40-frame-per-worker sweep ran
at 2880 x 1800 output on a loaded development machine after the wet-map sampling changes:

| Internal size | 8 workers | 12 workers | 14 workers |
|---|---:|---:|---:|
| 720 x 450 | 9.652 ms | 8.807 ms | 9.128 ms |
| 800 x 500 | 9.611 ms | 9.189 ms | 9.065 ms |
| 900 x 562 | 13.664 ms | 13.398 ms | 13.156 ms |
| 1152 x 720 | 18.096 ms | 15.980 ms | 16.407 ms |

The 12-worker set has the lowest total across these four sizes. The 14-worker setting is slightly
faster at 800 x 500 and 900 x 562. These times include world construction, FX and upscaling.
Concurrent system load inflated the frame costs, so repeat the sweep on an otherwise idle machine
before changing the worker count. The earlier three-run medians in the table are a prior baseline
from before the scene-pass optimization.

The post composite uses a per-frame 256-entry tone map for frames with bloom, motion blur and
color grading disabled, and a 1024-entry table over [0, 4] for the path that has them.
`tests/fx/fx_bench_post_composite.flow` measures the composite with tone mapping and vignette, then
adds bloom, motion blur, grading and grain in turn. At 12 workers it measured 0.54 ms at
1440 x 900 and 1.80 ms at 2880 x 1800 for the plain path. The earlier version of that path
measured 0.607 ms and 1.993 ms. This isolates one CPU stage. It does not predict full app frame
rate.

At vehicle speed the same benchmark reaches the full path, and three changes cut it from 3.27 ms
to 2.34 ms at 1440 x 900 and from 10.86 ms to 7.91 ms at 2880 x 1800. Bloom alone fell from
1.76 ms to 1.34 ms. The two bloom levels are folded into one buffer once per frame at cell
resolution, so the composite reads one bilinear footprint instead of two; the fold runs on
1/16 of the pixels and sits in the 0.84 ms bloom stage. Motion blur samples three points along
the ray in place of five, spaced over the same reach so the streak keeps its length; its part of
the composite fell from 2.52 ms to 1.99 ms with grading and grain included. Module globals that
the pixel loop read, such as the blur strength and the bloom grid size, are held in locals. In the
full-effects benchmark the post row, which is the whole frame with only post enabled, fell from
2.89 ms to 1.94 ms of above-baseline cost at 1440 x 900 night rain.

The `B` frame flow now breaks `FX BEGIN` into camera and light setup, shadow-map clear, terrain
shadow update and shadow caster raster. A focused benchmark measured both 768 x 768 and 1024 x 1024
map clears together at 0.060 ms on one worker. The clear is not a useful optimization target.

Shadow casters now skip the near map when their bounding sphere cannot reach it. They still render
into the far map. The shadow test checks a caster outside the near map. In the full-effects
benchmark, 2880 x 1800 night rain caster time fell from 7.72 ms to 5.56 ms. At 1440 x 900 it fell
from 6.18 ms to 5.44 ms. These are benchmark-stage measurements. The full frame still exceeds the
120 FPS budget at those native scene sizes.

Metal now applies all seven terrain material detail classes in a compute pass before readback. This
removes the CPU detail pass while preserving the full-resolution detail texture, fog fade and
GPU material class texture. It also avoids reading that class texture back to host memory.
In `tests/render/bench_detail.flow`, a moving 720 x 450 road scene resolved to
2880 x 1800 fell from 5.281 ms to 2.571 ms with 12 workers. Its measured raster and detail stage
fell from 3.506 ms to 1.253 ms. The 2880 x 1800 output scale took 0.321 ms total on Metal.
`tests/render/metal_raster.py` checks every terrain material class. `tests/world/test_render.flow`
passes on both the Metal path and the CPU fallback. The readout for Metal upsampling now stays
available when software rasterization is selected.

The wet sample reads tile indices and its horizontal weight from a table rebuilt once per frame.
The tile size is a run-time value, so deriving them at the pixel would cost two integer divisions
and two moduli there. The row terms are worked out once per scanline. In the full-effects
benchmark, the wet-night rows measured 11.29 to 11.10 ms at 1440 x 900 and 35.69 to 34.64 ms at
2880 x 1800, while the dry control rows moved by about 1%. All-view rows moved 5 to 8%. This is a
small effect next to the scene pass itself.

The wet-road mask now uses 8 px tiles through 640 px internal width and 16 px tiles above it. A
640 x 400 wet reflection check measured 0.205 mean luma difference between 12 px and 16 px tiles.
The weather test also checks the 8 px to 16 px image difference, puddle grip, reflections, rain and
snow. In the 720 x 450 wet-night benchmark, the 16 px mask measured a median 1.861 ms for scene
effects, down from 3.597 ms with the former 8 px mask. The full benchmark measured a median 4.945
ms, leaving about 3.39 ms of the 120 FPS budget for simulation, HUD, audio and presentation. The
fixed scene excludes those live app stages, so it does not prove 120 FPS.

The `B` flow profiler now separates `SCENE EFFECT PREPARE` from `SCENE EFFECT PIXELS`. This makes
wet-map generation and the per-pixel pass visible as independent costs.

Haze preparation skips quarter-resolution cells outside projected spotlight bounds. The light test
checks that visible headlight haze still changes the image alongside night, daylight and brake-light
behaviour.

Wet sampling reads road coverage first. Dry neighborhoods return before loading or interpolating the
puddle channel. Its pixel-to-tile sample coordinates use integer indexing for all supported 8, 12 and
16 px tiles. The weather test preserves puddle coverage, grip and image checks across those tile sizes.

The same panel now reports `CAR GEOMETRY`, `CAR BINNING` and `CAR SHADOW QUEUE`. The car selects
LOD 2 below 400 projected internal pixels. In the 720 x 450 emergency tier, that changed the
automatic car pass from LOD 1 to LOD 2. The image test bounds the silhouette difference between
LOD 1 and LOD 2 at 1.7 percent. Car triangle coverage now increments barycentric edge weights across
each row instead of recalculating three edge determinants per pixel. With that change, the car
test measured 0.642 ms at 720 x 450 LOD 2 and 4.409 ms at 1440 x 900 LOD 0 on Metal. The CPU
fallback measured 0.402 ms and 4.627 ms at those sizes. Both backend image checks pass. The car
timing guard now passes below its 6 ms threshold at 1440 x 900 on both paths.

After adding active-cell rejection to haze sampling, four 40-frame adaptive FX runs at 720 x 450
internal and 2880 x 1800 output had a 6.90 ms median frame, with individual runs from 6.30 to
9.59 ms. The host was under changing background load, so the spread is not a renderer comparison.
Median scene preparation was 1.00 ms, the scene pixel pass was 2.22 ms, and the broader FX end
stage was 6.21 ms. The focused benchmark excludes the live app's simulation, HUD, audio and window
presentation costs. It does not establish 120 FPS for the full driving app.

Two-run resolution samples at 12 workers and 2880 x 1800 output measured median frames of 6.09 ms
at 640 x 400, 6.13 ms at 720 x 450, 8.57 ms at 800 x 500 and 10.63 ms at 900 x 562. The 640
and 720 tiers were effectively tied in this sample. At 640 x 400, median scene preparation was
0.86 ms and scene pixel work was 1.71 ms. Host load varied between runs, so treat these as tier
guidance rather than a controlled renderer comparison.

A sequential scene-band comparison at 12 workers measured 6.43 ms with 8 rows, 6.21 ms with 16
rows and 6.80 ms with 32 rows per task. The weather regression produced identical output pixels
for all three settings. The renderer keeps 16-row tasks as its default.

The wet scene pass first checks screen rectangles for active lights and the precomputed road mask
for wet effects. Pixels outside shadow, light, wet-road, snow and moon coverage skip surface-normal
reconstruction. Haze still composites on those pixels. `tests/fx/fx_test_weather.flow` passes after
the change. With 12 workers, scene pixel work fell from 1.626 ms to 1.370 ms and the full frame
fell from 5.542 ms to 5.187 ms in the compared runs. The CPU fallback measured 6.570 ms for the
full scene versus 5.187 ms on Metal. A later Metal run with 14 workers measured 4.969 ms. These are
individual runs, so use them as
stage evidence and repeat the benchmark when tuning the scene.

At the adaptive 720 x 450 tier, the latest wet-night scene run is 4.969 ms. The current LOD 2 car
pass measured 0.642 ms, and the full drive-session physics benchmark measured 0.795 to 1.006 ms per
simulated display frame at 120 Hz under host load. A simple sum leaves roughly 1.7 to 1.9 ms for
other work in an 8.33 ms frame. These are separate workloads, so this is only a budget estimate.
The native app was relaunched at 3024 x 1736 output. At 1200 px internal width, low-speed samples reached 117 to 118 FPS. Under sustained load, the controller moved to what was then the 900 px emergency tier and recovered to 109 to 112 FPS. Startup frames were slower while the window initialized.

The live quality controller uses the measured frame interval to choose its tier. Metal upscaling overlaps HUD work, so summed CPU stage timings can exceed the time between presented frames. The controller now uses an 8.8 ms frame interval budget to retain the 1200 px tier near 117 FPS when the display cadence stays in range. It falls back to the 1200 px floor under heavier load, which every stage now shares.

The adaptive controller uses a 1200 px internal-width floor at every stage. Vegetation density, tree LOD thresholds, and the 1.2 km world view range stay fixed across quality stages. Tree density and range no longer change as the controller responds to frame time. Two 1,400-frame headless replays at 2880 x 1800 measured 6.75 and 6.91 ms mean
frame work, with 13.05 and 13.57 ms worst frames. Both means are within the 8.33 ms budget, and
their later sampled rates exceed 120 FPS after adaptive quality settles. The replay reached the
1200 x 690 stage-four fallback. That native window run reached what was then the 900 x 517 stage-five fallback; every stage now keeps a 1200 px floor. Low-speed samples reached 117 to 118 FPS. Frames dipped below 100 FPS before the final tier settled at 109 to 112 FPS. Repeat the headless run with
`FLOW_DRIVE_REPLAY_120=1 flow record apps/drive/replay.flow --frames 1400 --skip 1500
--out /tmp/drive-replay-120`. The full stage line prints every 120 frames in live and headless runs.
The replay also prints the five largest raw profiler stages from its worst frame after startup.
All stages use vegetation density 0.75, tree LOD bias 0.80, and a 1.2 km world view range. The minimum internal width is 1200 px at every stage. Terrain detail comes from a 1024 x 1024 procedural table. The trees are procedural meshes with vertex colours.

The frame pipeline reports the live car sub-stages alongside renderer timings. The live run showed 4,143 world instances at both the stage-three to stage-four transition and after settling. The headless scene comparison submitted 46,100 and 46,137 triangles, with 4,599 instances in each stage. Headless scene benchmarks cannot reproduce the complete frame.

The macOS Metal presenter now updates each triple-buffered HUD overlay from its dirty rectangle.
It clears the previous rectangle for that slot and copies the current rectangle. This replaces a
full 4-byte-per-pixel overlay upload whenever the HUD version changes. `PRESENT UPLOAD` measures
base fallback and overlay buffer work together. The standalone C test checks row copies, stale
pixel clearing, and no-overlay frames. A live native run measured present and upload timing across several minutes of interactive frames.

## Rendering direction

The Metal backend rasterizes world triangles and reads colour and depth back for CPU scene effects.
The live driving app now queues output scaling on Metal without waiting immediately. Its HUD work
runs while the scale command is in flight. The presenter submits after scaling on the same command
queue. Before reusing the shared scale buffers, the next frame waits only if the previous present
still uses them. Paused frames keep synchronous scaling because they modify and cache output pixels.
If Metal presentation fails, the runtime waits before its CPU fallback reads the buffer. Headless
render callers stay synchronous unless they opt in. The native regression compares asynchronous
and synchronous scale output byte for byte. The scale GPU metric reports the last completed scale
command while async mode is active. The scale CPU metric reports submission and any buffer-reuse
wait for the current call.

This overlaps upscale execution with HUD construction. The render and CPU scene-effects readback
boundary remains. A full app run is still needed to measure the change in presented frame time.

Performance work should keep a small set of reproducible scene benchmarks with fixed output size,
internal size, camera path, quality level and worker count. Each renderer change should report CPU
stage time, GPU execution and wait time, readback time, frame time and image checks. This keeps
quality changes tied to measured frame cost.

World streaming and geometry detail should follow the camera's path and speed. Near, middle and far
world work should have separate budgets. Adaptive quality lowers scale after eight consecutive
over-budget frames and a 12-frame dwell. A severe overrun can lower scale by two levels at once.
Six consecutive frames above twice the budget lower resolution by up to two levels or advance the
quality stage. One isolated hitch leaves the current quality in place. The app skips adaptive
decisions during the first 240 frames while the world and renderer populate startup caches; the
streaming burst runs to about frame 175. Other
over-budget frames use the EMA against a 9 ms budget. The usual downshift needs eight samples above
108 percent of budget and a 12-frame dwell. Stages four and five need 24 samples and a 60-frame
dwell before dropping resolution. Recovery needs 90 under-budget samples and a 120-frame dwell.
Stage five only recovers when the EMA stays below 90 percent of budget, which keeps the app at its
fast tier until it has room for 120 Hz. Every stage keeps at least 1200 internal pixels when the
output is at least 1200 pixels wide. Stage five disables particles and object shadows. Stages one and two skip wet-road effects and reflections.
The terrain shadow ring stays disabled. The `B` panel shows the active quality stage.

## Parallel work boundaries

Contributors can work in these areas independently:

| Work area | Source folder | Integration seam |
| --- | --- | --- |
| Raster stages and materials | `libraries/game-engine/src/render` | Raster API and stage timings |
| Metal backend | `libraries/game-engine/native/metal` | `drive_metal_*` C ABI |
| Terrain, roads and streaming | `libraries/game-engine/src/world` | `wscBegin` and world query APIs |
| Nature assets | `libraries/game-engine/src/nature` | World templates and detail table |
| Camera and visual effects | `libraries/game-engine/src/fx` | `FxConfig`, `FxIn` and frame hooks |
| HUD and vehicle display | `libraries/ui/src` | Display buffer and telemetry structs |
| Vehicle units and handling | `libraries/vehicle-sim/src` | Vehicle state and parameters |
| Live app integration | `apps/drive/src/drive` | Session, controls, frame loop and profiling |

Changes in a bundled Flow module require regenerating `apps/drive/src/bundle` with
`python3 tools/amalgamate.py tools/drive_full_bundles.txt`.

## Haze compute experiment

The quarter-resolution headlight haze field has a Metal compute implementation with a CPU
fallback. The CPU path stays enabled by default. On the M4 Max, a 640 x 400 benchmark measured
0.761 ms of scene preparation with the CPU path and 0.782 ms with Metal enabled. At 720 x 450,
the corresponding samples were 0.908 ms and 0.872 ms. Metal's complete call took 0.191 ms and
0.227 ms, including buffer copies and the command wait. The small and inconsistent frame change
does not justify enabling the GPU path by default.

The light test compares the raw haze buffers for the same scene. Three of 48,000 RGB field values
differed by more than 0.01. `fx_set_haze_gpu_enabled` switches the backend for a controlled run.
The `B` profiler panel includes `HAZE GPU TOTAL`, which reports compute, copies and wait time when
the Metal path runs.

The CPU scene pass now builds a row mask for active haze cells and skips haze sampling on output
rows that cannot touch those cells. An interleaved benchmark measured 640 x 400 at 6.302 ms with
the mask and 6.565 ms without it. Scene pixel work was 1.888 ms and 1.936 ms. At 720 x 450, frame
time was 9.611 ms and 9.831 ms, while scene pixel work was 3.241 ms and 3.366 ms. A worker sweep
at 720 x 450 measured 8.997 ms with 8 workers, 8.713 ms with 12, and 9.173 ms with 14. The host
had several busy background processes during these runs. Separate 720 x 450 measurements ranged
from 8.158 ms to 9.831 ms, which crosses the 8.33 ms frame budget. The host load makes this a noisy
estimate. Live app timing still needs a user run because the headless scene benchmark omits the full
window and input loop.

Quality stage two and the emergency stage skip wet surface rendering. At 640 x 400, a paired run measured
6.255 ms with wet rendering and 5.778 ms without it. Scene pixel work fell from 1.875 ms to
1.352 ms. A paired 720 x 450 run measured 7.469 ms and 6.180 ms. Vehicle grip continues to read
the weather surface data, so this quality cut changes the image pass.

A fresh Metal run with wet rendering disabled measured 4.448 ms at 640 x 400 and 5.092 ms at
720 x 450, with the same 2880 x 1800 output and 12 workers. The 720 image adds 26.5 percent more
internal pixels and costs 0.64 ms in this sample. Those measurements predate the current 1200 px floor. The renderer benchmark excludes the full app's vehicle mesh, simulation, HUD and event loop. The latest live profile reached 119.6 FPS at stage five with object shadows disabled. Stage four at 1200 internal pixels measured about 104 to 110 FPS on this host.
`fx_bench_adaptive.flow` now
reports the selected wet-render setting correctly for single-setting runs.

The scene pass also builds a compact light list per output row. At 640 x 400 with four lights, an
interleaved scan measured 2.619 ms of scene pixel work with row lists and 2.801 ms with the full
light scan. At 720 x 450, scene pixel work measured 2.587 ms and 2.674 ms, with full benchmark
frames of 8.158 ms and 8.209 ms. The frame and GPU measurements had larger host variation.
Headlight, brake-light and weather image tests cover the row lookup path.

The Metal raster now packs worker triangle records into one reusable shared buffer and submits one
draw call. The profiler flow uses one shared bar track instead of a background rectangle on every
row. The status line sits above the top-right profiler, keeping both inside one window dirty region.
In a live 3024 x 1736 output sample at 0.40 internal scale with 12 workers, raster draw measured
2.4 to 2.5 ms, the hidden profiler overlay measured 0.02 to 0.03 ms, and present upload measured
0.01 ms. Frame rate was 109 to 113 FPS, with 8.7 to 9.1 ms of measured frame work. This short
interactive sample is not a controlled before-and-after benchmark. The profiler itself adds draw
cost while visible.
