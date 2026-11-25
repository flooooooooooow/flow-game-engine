# Metal renderer

The driving app can use Metal for opaque triangle rasterization, vertex color
interpolation, fog, ordered fading, material IDs and depth testing. The backend
runs on the Apple M4 Max used for this implementation.

Build from the repository root:

```sh
tools/build_metal.sh
python3 tools/amalgamate.py tools/drive_full_bundles.txt
flow gfx apps/drive/main.flow
```

The build script expects the Flow checkout at `../flow`. Set `FLOW_RUNTIME_DIR`
to its `runtime` folder when the checkouts are elsewhere.

The renderer loads `build/metal/libdrive_metal.dylib` automatically. Set
`FLOW_DRIVE_METAL=off` to use the CPU renderer. An explicit library path can be
provided through the same variable. Missing libraries, unsupported devices and
failed command buffers fall back to CPU rendering. A backend failure disables
Metal for the rest of the process.

## Pipeline

Scene traversal, LOD, lighting, projection and near clipping retain the existing
Flow implementation. It produces the same 16-word triangle records for both
backends. Metal consumes these records directly as vertex input. Buffers and
render targets persist across frames; targets are recreated when resolution
changes. Color and inverse depth return to the existing CPU buffers after the
command buffer completes. The material ID attachment returns only when surface
detail is enabled. Adaptive drive quality disables that pass and skips its
readback.

Depth uses inverse view distance scaled by the near plane. This preserves the
software renderer's larger-is-nearer ordering and permits hardware depth testing.
The color shader uses screen-space interpolation, the existing RGB fog table and
the same 8 by 8 Bayer fade pattern.

Water shading, surface detail, shade overlays, sky, shadows, particles, cockpit and
post processing still execute on CPU. Output scaling uses a separate Metal compute
submission. The window presenter submits a Metal draw to the CAMetalLayer and returns
without waiting for the drawable. The HUD overlay remains a CPU surface. Its Metal
buffer now receives dirty rectangles, with each of the three presentation slots clearing
its own previous rectangle. The `PRESENT UPLOAD` profiler row reports those copies and
any base-frame fallback copy. The renderer still synchronizes once to read its attachments
back for CPU work. Cockpit mirrors invoke the renderer separately. Physics and audio are
unchanged.

## Validation

`python3 tests/render/metal_raster.py` checks actual Metal output for overlapping
triangles in both submission orders, inverse depth, material IDs, untouched
background, zero-coverage fading and target resizing. The driving app was also
recorded through two headless frames with Metal active. The inspected capture
contains the chassis, road and scenery. The recorder has no audio backend.
Native window interaction was left for manual testing.

The effects benchmark runs day and night rain at 1440x900 and 2880x1800 with
12 CPU workers. Each case runs 24 frames and measures the last 16. Shader
compilation and initial allocation fall within warmup. CPU and Metal runs are
sequential on this machine; results include normal scheduling noise. These are
renderer workloads, not driving FPS or full vehicle physics measurements.

```sh
FLOW_DRIVE_METAL=off flow run tests/fx/fx_bench.flow
FLOW_DRIVE_METAL="$PWD/build/metal/libdrive_metal.dylib" flow run tests/fx/fx_bench.flow
```

Stage timings are nested. `fx_end` contains rasterization, scene effects,
particles, cockpit, post processing and resolve. `raster_effects` contains GPU
work and the retained CPU material passes. GPU execution is contained within
command-buffer waiting, so those columns must not be added together. Upload
includes packing triangle records and copying the fog table. Readback is the
copy of the three completed attachments from a shared staging buffer into Flow buffers.
A GPU blit fills this staging buffer before the command buffer completes.

## Measured frame cost

Milliseconds per frame. Raw measurements are in [the timing data](benchmarks/metal-2026-11-20.json).

### 1440x900

| Configuration | CPU day | Metal day | CPU rain | Metal rain |
|---|---:|---:|---:|---:|
| world only (effects off) | 13.24 | 10.14 | 12.41 | 8.80 |
| shadows (maps, ring, scene pass) | 16.04 | 12.68 | 16.90 | 13.56 |
| particles (2600) and precipitation | 12.28 | 9.29 | 12.19 | 9.63 |
| lights, wet roads, haze (night rain) | 12.39 | 9.66 | 19.62 | 18.63 |
| post: exposure bloom glare blur grade | 14.75 | 13.36 | 14.35 | 12.85 |
| cockpit interior | 10.97 | 11.45 | 11.44 | 11.84 |
| cockpit interior and 3 mirrors | 12.83 | 12.61 | 13.86 | 12.77 |
| car details (lamps, plates, discs) | 13.81 | 10.09 | 14.49 | 9.92 |
| all but the cockpit | 23.29 | 19.20 | 31.88 | 29.45 |
| all, cockpit view | 22.10 | 22.16 | 30.45 | 28.56 |
| all, hood view with wipers | 19.64 | 17.47 | 28.09 | 25.77 |

Full chase-view effects, stage means:

| Stage | CPU day | Metal day | CPU rain | Metal rain |
|---|---:|---:|---:|---:|
| transform | 1.133 | 1.194 | 0.923 | 1.003 |
| raster_effects | 10.455 | 5.682 | 10.583 | 6.049 |
| resolve | 0.714 | 0.768 | 0.580 | 0.651 |
| fx_begin | 2.309 | 2.258 | 3.517 | 3.566 |
| fx_end | 19.795 | 15.777 | 27.166 | 24.662 |
| interior | 0.000 | 0.000 | 0.000 | 0.000 |
| fx_post | 3.056 | 3.133 | 2.832 | 3.011 |
| upload | 0.000 | 0.134 | 0.000 | 0.135 |
| encode | 0.000 | 0.064 | 0.000 | 0.072 |
| gpu | 0.000 | 0.601 | 0.000 | 0.678 |
| wait | 0.000 | 0.900 | 0.000 | 0.951 |
| readback | 0.000 | 0.494 | 0.000 | 0.492 |

### 2880x1800

| Configuration | CPU day | Metal day | CPU rain | Metal rain |
|---|---:|---:|---:|---:|
| world only (effects off) | 100.28 | 31.94 | 106.90 | 33.05 |
| shadows (maps, ring, scene pass) | 70.63 | 46.74 | 68.08 | 47.73 |
| particles (2600) and precipitation | 56.47 | 34.22 | 57.80 | 32.89 |
| lights, wet roads, haze (night rain) | 57.95 | 32.93 | 79.95 | 57.51 |
| post: exposure bloom glare blur grade | 66.08 | 44.37 | 66.15 | 43.59 |
| cockpit interior | 46.85 | 28.69 | 51.02 | 30.69 |
| cockpit interior and 3 mirrors | 50.86 | 34.03 | 53.00 | 35.09 |
| car details (lamps, plates, discs) | 57.34 | 30.43 | 56.46 | 30.94 |
| all but the cockpit | 80.78 | 54.43 | 102.85 | 76.72 |
| all, cockpit view | 72.95 | 53.57 | 103.43 | 70.64 |
| all, hood view with wipers | 101.79 | 46.25 | 101.18 | 66.02 |

Full chase-view effects, stage means:

| Stage | CPU day | Metal day | CPU rain | Metal rain |
|---|---:|---:|---:|---:|
| transform | 2.604 | 2.492 | 2.057 | 1.987 |
| raster_effects | 43.374 | 19.567 | 43.121 | 20.532 |
| resolve | 2.355 | 2.293 | 1.861 | 1.802 |
| fx_begin | 2.434 | 2.317 | 3.824 | 3.630 |
| fx_end | 75.234 | 50.833 | 95.765 | 71.782 |
| interior | 0.000 | 0.000 | 0.000 | 0.000 |
| fx_post | 9.754 | 9.523 | 9.143 | 8.794 |
| upload | 0.000 | 0.379 | 0.000 | 0.382 |
| encode | 0.000 | 0.076 | 0.000 | 0.086 |
| gpu | 0.000 | 1.799 | 0.000 | 1.942 |
| wait | 0.000 | 2.340 | 0.000 | 2.574 |
| readback | 0.000 | 1.723 | 0.000 | 1.753 |

The largest remaining costs are CPU material/effect passes and post processing.
The GPU execution column includes the attachment blit. These measurements do
not establish native display FPS, input latency, or vehicle physics cost.
The benchmark uses the effects car details rather than the full driving app's
car mesh and HUD. Individual scene and particle timers are not separately
recorded here; their costs remain inside `fx_end`. The raw data preserves every
stage recorded by this benchmark and every tested configuration.

## Native driving app target check

On the Apple M4 Max, the latest live app samples held between 119.7 and 120.8
FPS while stationary. The output was 3024x1734 at tier 3, a 24% internal render
scale and 2,163 world instances. Simulation took 0.42 to 0.58 ms. Raster
transform took 0.35 to 0.54 ms, raster draw 1.12 to 1.38 ms, post processing
0.32 to 0.43 ms, and resolve 0.47 to 0.81 ms.

Moving performance remains unmeasured. The current 120 FPS observation uses a
reduced internal image. A two-second CPU sample shows time in the car shading
pass and synchronous Metal raster wait. Frames with detail disabled skip the
material-class readback. The app prints one `DRIVE PERF` line every 120 frames
to show its active tier and stage costs.

## Scene pass

The raster command buffer can also run the scene pass of `fx.fxcore` (shadows, the moon, lights, snow) on
its colour and depth textures before the readback. `rr_metal_scene_request` asks for it for the next frame,
`rr_metal_scene_applied` says whether it ran, and `rr_metal_depth0` gives the depth as it was read back, so
the caller can find the pixels it drew over afterwards. The kernel is `native/metal/scene.metal`, and
`tools/build_metal.sh` turns it into a C string for `raster.m`. See the section on the GPU in
`docs/realism-fx.md` for what stays on the CPU and how the two paths were compared.

## Post pass and resolve

`rr_metal_post_request` hands the post composite of `fx.fxpost` to the coming `rr_resolve`, which then runs
bloom chain, composite, flare ghosts, antialias, sharpen and scale as one command buffer (`native/metal/post.metal` and
the scale kernel). The colour buffer is read in place. `rr_out_ptr` and `rr_render` wait for that command
buffer, so the HUD draws on a finished image and the next frame does not write a buffer the GPU still reads.

## Sky

The sky is painted on the GPU before the readback, into every pixel no triangle covered
(`native/metal/sky.metal`). `skyGrid` evaluates the smooth part of the sky at the points of the grid and
`skyPaint` fills each sky pixel from the four points around it, or evaluates it whole near the sun and the
moon, with the stars at every pixel at night. Both follow `rr_sky_eval`, `rr_sky_pixel` and `rr_sky_rows`
term for term. The CPU sky pass is skipped on such a frame.

`FLOW_DRIVE_SKY_GPU=off` or `rr_set_sky_gpu_enabled(false)` selects the CPU sky. `rr_sky_gpu_used` reports
what the last frame did. The sky debug colour always uses the CPU.

`tests/fx/fx_test_skygpu.flow` draws the same frame both ways in four states (clear day, overcast day,
clear night, dusk) and compares the sky pixels. In the last run 14 to 31 of 250,000 differed, each by one
level.

At 3024 x 1732 the raster stage with its sky went from 4.7 to 3.4 ms by day and from 6.8 to 3.4 ms on a
clear night.

## Shade triangles and the overlay

After the sky, a second render pass draws over the world image with the depth of the world.

The shade triangles of `rr_band_shade` come first (`native/metal/shade.metal`): car shadows, skid marks and
lamp quads. The fragment reads the colour behind it and the stored 1/z, so the depth test and the multiply
or add are the ones of the CPU loop.

The overlay comes next. It is a shader the caller supplies with `rr_metal_overlay_shader`, and one frame of
it is asked for with `rr_metal_overlay_request`. The source defines three functions:

- `overlayVertex` gets the running vertex number and up to four buffers.
- `overlayOpaque` writes colour and 1/z with the depth test and write of the world.
- `overlayBlend` reads the colour behind it as `[[color(0)]]`, with the depth test and no depth write.

The car pass of the UI library is the one overlay today (`libraries/ui/native/metal/car.metal`).
`tools/build_metal.sh` copies it to `build/metal/car.metal`, where `carvis.cv_render` reads it.

The order on the GPU is world, ground detail, sky, shade triangles, overlay, scene pass. It is the order of
the CPU frame. The overlay stays on the CPU when the sky or the shade triangles do, because its glass must
blend over the sky and must not be darkened by the shadow under the car. The `rr_set_overlay` callback asks
`rr_overlay_gpu_used` and returns when the GPU drew the frame.

`FLOW_DRIVE_SHADE_GPU=off` and `FLOW_DRIVE_CAR_GPU=off` select the CPU paths.

Before this the scene pass ran on the GPU ahead of a car drawn on the CPU, and the pixels behind the car
glass kept the lighting of the surface behind the glass alone. With the car on the GPU the scene pass sees
the glass again, as it does on the all CPU path.

`tests/carvis/carvis_test_gpu.flow` renders eight views of two cars both ways. Between 3 and 242 of 22,000 to
320,000 car pixels differ by more than 3 levels, and the mean difference is under 0.04 levels. The flakes of
the paint are placed by a hash of the surface position, so a few flake pixels land differently. The same
test compares the shade triangles: 9 and 17 bytes of over 110,000 differ by more than one level.

The car pass with its transform, measured as a frame with the car less a frame without:

| Size | CPU | GPU |
|---|---|---|
| 1210 x 694 | 1.6 to 1.8 ms | 0.6 ms |
| 1440 x 900 | 2.9 to 3.2 ms | 0.7 to 1.3 ms |
| 3024 x 1732 | 6.7 to 7.1 ms | 0.8 to 1.1 ms |

## Readback

The colour and depth buffers of the renderer are page aligned, and the backend blits both textures into
them as shared buffers (`drive_metal_readback_buffers`). Nothing is copied row by row on the CPU. At
3024 x 1732 that copy was 1.3 ms. On a frame whose scene pass ran on the GPU the depth is also kept in the
readback buffer, because the CPU scene pass compares its depth with the depth as it came back.

The CPU still waits for the GPU once per frame, for as long as the raster and its kernels take: about 0.9 ms
at 1210 x 694 and 1.7 to 3.3 ms at 3024 x 1732. `tests/fx/fx_bench_scene.flow` prints the stages of the call.

The wait can go only when nothing on the CPU reads or writes the image before the resolve. These still do:
the water triangles, the wet ground and its reflections, the terrain shadow ring, particles and
precipitation, the cockpit, mirrors and wipers, the exposure measurement and the sun visibility test.
