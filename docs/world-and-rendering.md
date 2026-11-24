# World and rendering

This document records what was measured before the renderer was built, the path chosen, and
then how the world and the renderer work. Sections 1 and 2 are the measurements and the decision.
Sections 3 to 8 describe what was built and what was measured on it. Machine: Apple M4 Max, 14 cores, macOS 25.2, Flow 2.0.0.
All timings are wall clock from `clock_gettime_nsec_np`.

## 1. What is possible

### 1a. Retina handling in the Flow window

`gfx_open(w, h, title)` makes a framebuffer of w by h pixels. On a Retina display the window
system scales it up by two, which blurs it. `gfx_open_hidpi(w, h, title, flags)` makes a window of
w by h points with a framebuffer in device pixels, and `gfx_metrics(g)` reports the framebuffer
size, the pixels per point and a generation number that changes when the window is resized or
moved to another display. In `runtime/gfx_macos.m` the hidpi path draws the image at its own size
in points with `kCGInterpolationNone`, so one framebuffer pixel is one screen pixel.

`gfx_blit_rgb` does no scaling. It copies packed RGB8 into the RGBA framebuffer with a NEON loop.
Scaling is the program's job. A copy of that loop timed in isolation (best of 20, cache warm):

| Framebuffer | Blit |
|---|---|
| 480 x 360 | 0.010 ms |
| 960 x 720 | 0.041 ms |
| 1440 x 900 | 0.077 ms |
| 2880 x 1800 | 0.306 ms |

The recorder honours `gfx_open_hidpi` through `FLOW_GFX_RECORD_SCALE`. A 720 x 450 point window
with scale 2 reports 1440 x 900 pixels and scale 2.0, which was checked with a small probe. The
cost of the Core Graphics draw in `drawRect` and the compositor was not measured. Opening a window
was ruled out for this work, so real presentation on a Retina panel is unverified.

### 1b. Metal render jobs

`lib/stdlib/gpu_render_host.flow` runs here. `examples/gpu/vgpu/instanced_rendering.flow` passes on
Metal. The job model is a batch: the program writes a job directory (`job.txt`, shader sources,
buffers), a separate host process (`runtime/gpu_render_metal.m`) replays it and writes the output
texture to a file as RGBA8. A job with 125,000 instances at 2880 x 1800 rendered in 0.15 s of host
time, and the smallest job takes 0.03 s of host time. That is the cost of a process launch plus
shader compilation on every frame. There is no persistent device, no window presentation and no
way to keep buffers between frames. At best that is 6 frames per second for a heavy scene and 30
for a trivial one, before the program has written the job files. It renders offscreen at high
resolution and reads the frame back as a file, which is useful for stills and not for a drive loop.

### 1c. Software rasteriser cost and threads

`render3d.flow` is capped at 640 x 480 (`R3D_MAX_W`) and has one thread, so it cannot reach a
Retina size. A new rasteriser was written in `libraries/game-engine/src/render/raster.flow`: bands of rows are given to
threads, each band is cleared, painted with the sky and then every overlapping triangle is drawn.
`parallel for` compiles to a serial loop on this machine, because Flow's OpenMP probe looks for
`-lomp` without the Homebrew library path and fails. `thread_spawn` and `thread_join` from
`stdlib/concurrent.flow` work: sixteen pthreads ran a floating point workload in 36 ms against
287 ms serial.

Measured on a synthetic terrain with 260 chunks of 33 x 33 vertices over eight detail levels,
about 57,000 to 75,000 triangles after culling, fog per pixel, edge smoothing and scaling to
the output size. Time is stage A (transform), stage B (raster) and stage C (smoothing and scale).

| Internal = output size | 1 thread | 4 threads | 14 threads |
|---|---|---|---|
| 480 x 360 | 6.4 ms | 2.0 ms | 1.3 ms |
| 960 x 720 | 12.3 ms | 3.6 ms | 1.9 ms |
| 1920 x 1440 | 31.3 ms | 8.8 ms | 3.9 ms |
| 2880 x 1800 | 53.4 ms | 14.8 ms | 6.3 ms |

The single thread figure for 2880 x 1800 hit the per-thread triangle cap (70,000), so it is a
slight underestimate.

### Conclusion

The chosen path is a multithreaded banded software rasteriser at an internal resolution that is
scaled to the Retina framebuffer, with an edge-smoothing filter. At 2880 x 1800 the synthetic scene
costs 6.3 ms on 14 threads, so native Retina resolution fits inside a 16 ms frame with room for the
world. The Metal path is rejected for interactive use because every frame is a process launch and
a file round trip. A hybrid has nothing to offer, since the only thing the GPU path could add is
speed, and it is slower. Flow has what is needed for the CPU path: a HiDPI window and threads. The
problems found on the way are in `docs/compiler-notes.md`, items 10 to 15.

The single thread figure for 2880 x 1800 in the table hit the per-thread triangle cap (70,000), so it
is a slight underestimate.

## 2. How the frame is built

```
drive_world.flow
  drive.appview   input, camera, adaptive resolution, HUD, frame loop
  drive.appworld     vehicle session with the world adapter, road-following driver for the replay
  world.scene       sky, light and fog from time and weather; queues terrain, objects, soups
    world.stream      quadtree selection, chunk pool, parallel generation, seam steps
    world.objects     tile pool of trees, rocks, posts; the buildings of four towns
    world.soup        triangle soups: road markings, the sea, the car and its shadow
  render.raster     the rasteriser (three stages below)
  world.chunk       one 33 x 33 terrain chunk from the height function
  world.terrain, world.road, world.base, world.noise   the height function
  world.weather, world.surface, world.interface, world.atmosphere, drive.worldlink   physics side
```

The rasteriser works in three stages. Every stage hands out work to the threads with an atomic
counter, except the first scatter pass, which gives each thread its own records.

1. Transform. Scene items are taken nearest first. A terrain item projects its 33 x 33 vertices once
   and emits two triangles per cell. An instance item projects its mesh or emits one upright
   triangle that faces the camera. A soup item projects its triangles. Each thread writes screen
   space triangle records into its own buffer and counts, per band of rows, how many records touch
   the band. A scatter pass then writes one index list per band.
2. Bands. A thread takes a band of rows, clears its depth, draws the records in the band's list and
   paints the sky into the pixels that nothing covered. Depth is 1/z. Colour is interpolated across
   the triangle and the fog is looked up per pixel from the depth. Shade triangles (the shadow
   patches) multiply the colour where they lie on a surface.
3. Resolve. An edge-smoothing filter runs over the image. When the internal size equals the
   framebuffer size the result is written straight into the RGB buffer that `gfx_blit_rgb` copies.
   Otherwise a bilinear scale follows.

Everything on the hot path is scalar code over raw pointers. No function there returns a struct, so
the profiling hook in compiler note 9 is not paid.

## 3. The world

The world is 16384 m by 16384 m, centred on the origin, y up. Everything below is deterministic and
needs no files.

### Height function

`wtHeight(x, z)` in `world.terrain` is the one source of truth. The renderer's chunks, the physics
window and the tests all call it.

- `world.base` builds the ground from gradient noise (`world.noise`). A domain warp of 240 m bends
  the coordinates. Six octaves of hills, a ridged field for mountains inside regions chosen by a
  slow noise, fine detail of about 2 m, lake basins cut below the water level, and a fall to the sea
  near the edge of the world. A plain around the start is flat to a radius of 1.5 km and the relief
  grows to full strength at 4.2 km.
- Four towns have flat discs of 140 m radius with a 90 m blend.
- Roads are blended in last. Within the carriageway the height is
  `elev + crown (1 - (d / hw)^2) - bank d`, where d is the signed lateral offset from the road,
  hw the half width, `crown` 0.05 to 0.09 m and `bank` the superelevation slope. Beyond the edge the
  road level blends into the ground over 16 to 40 m, wider where the cut or fill is deeper.

A query costs about 170 ns on this machine. The query allocates nothing and writes no shared state,
so any number of threads can call it.

### Roads

`world.road` builds four roads when the world starts, in 50 ms. A road is a polyline with a node
every 6 m. Road 0 passes through the origin with 2.6 km straight in each direction, then follows
the ground, avoids water, wanders and turns back near the edge. Road 1 (asphalt) and road 2
(gravel) branch from it and road 3 (dirt) branches from road 1. Each node has an elevation, which is
the mean ground height over 40 nodes, smoothed so that grades above 10 percent are blended out where
the ground allows it, a heading and a banking slope `0.08 clamp(100 k, -1, 1)` where k is the
curvature. A 128 m bucket grid finds the nearest segment. The test `tests/world/test_road.flow`
compares the height across the road with the formula above at 150 points and finds no difference
beyond 1e-6 m.

### Surfaces and colour

`world.surface` classifies a point as grass, asphalt, gravel, dirt, rock, snow, sand or water from
the road, the height, the slope and a noise. The renderer colours the ground from the same
classification that the tires read, so the picture and the friction agree. Snow cover and wetness
are applied at draw time from the live weather, so changing the weather does not regenerate any
chunk. Forest density darkens the grass colour, so a far forest reads as forest before its trees
draw.

### Objects

Objects live in 128 m tiles filled on demand from hashes. A tile holds up to 130 conifers, 130
broadleaf trees, 24 rocks and 14 road posts. Within 130 m a tree is a mesh of 30 to 42 triangles
with a blob shadow on the ground. From 130 m to 1600 m a tree is one triangle that faces the camera,
shaded from dark at the foot to light at the top. Beyond that the forest is the dark ground colour.
The meshes, the impostors and the far edge fade into each other, see section 9. The towns hold 185
houses that draw as meshes up to 9 km.

### Streaming and level of detail

The terrain is a quadtree of chunks. Level L covers 32 x 2^L metres with a vertex every 2^L metres,
and the root, level 9, covers the world. A node splits while the camera is nearer than size x
quality, which keeps the cell size on screen between about 3 and 8 pixels. Nodes outside the view
frustum or beyond the far distance are dropped.

- The pool is fixed. 900 chunk slots hold 11.8 MB of heights, normals and colours. A hash table finds a
  chunk from its level and index. The oldest chunk that is not in use is evicted. The four coarsest
  levels (85 chunks) are generated at start and pinned, so every region always has an ancestor.
- Missing chunks are generated on all threads, nearest first, up to a budget per frame (24 chunks in
  the live loop). A chunk costs about 0.7 ms on one thread. Until a chunk is ready the nearest
  resident ancestor is drawn in its place, so the picture has no hole.
- Seams close without skirts. Where a chunk borders a coarser one, the edge vertices that the coarser
  chunk does not have are moved onto the straight line between their neighbours (`rr_grid_height`).
  The coarse chunk's vertices are also vertices of the fine chunk, so the two edges coincide.
  `tests/world/test_seams.flow` checks every shared edge of three real frames (1299 pairs, 214 of
  them across levels) and a synthetic pair at factors 2 and 4, and finds a gap of 3e-5 m at most. It also
  turns the stitch off and confirms that the test then fails.
- Lakes and the sea are drawn as heights raised to the water level with a depth colour. The physics
  height under a lake is the lake bed. The sea beyond the coast is two grids of flat quads centred on
  the camera.

### Physics side

The weather, the surface table, the atmosphere, the wind and the vehicle adapter are described in
`docs/world-interface.md`. The adapter applies friction, rolling resistance and air density to the
existing vehicle model and adds wind and exact gravity after each step, without editing
`libraries/vehicle-sim/src/vehicle`. Its tests are `test_atmosphere`, `test_surface`, `test_gravity` and
`test_vehicle_link`. The braking distance from 100 km/h is 35.65 m dry and 56.30 m at mu 0.62, a ratio
of 1.579 against 1/0.62 = 1.613. The drag at 3000 m is 0.74214 of the sea-level drag, equal to the ISA
density ratio. A free body in a constant crosswind follows the closed-form drift to 0.08 percent.

The existing model drives on a terrain grid, so the session fills an 80 m window of 0.5 m cells from
`wtHeight` around the car and refills it when the car comes within 14 m of the edge. A refill takes
about 4 ms and happens about once a second at 40 m/s. Between nodes the window differs from
`wtHeight` by 4 mm at most (`test_height_agreement`).

## 4. Rendering choices

| Item | Choice |
|---|---|
| Anti-aliasing | A single pass edge filter in the style of FXAA, without the end-of-edge search. It finds edges from the luma of the four neighbours and blends toward the neighbour across the edge. A small sharpening term applies to flat areas. When the internal size is below the framebuffer the bilinear scale adds to the smoothing. |
| Sharpness | The window is opened with `gfx_open_hidpi`, so the framebuffer is in device pixels. The renderer writes the framebuffer size, and the internal size is a fraction of it. At native size every pixel is a screen pixel. |
| Text | The HUD uses `gfx_text_ex` at pixel sizes multiplied by the display scale, so glyphs are drawn at native resolution. Numbers go through a ring of buffers and nothing is allocated per frame. |
| Aerial perspective | Per-pixel fog from depth, `1 - exp(-k d)`, with k from the weather (1.1e-4 per metre when clear, 1.6e-3 in fog) and reduced with the camera altitude. The fog colour is the horizon colour of the sky. |
| Sky | A gradient from zenith to horizon, a sun glow and a disc. The colours come from the sun elevation, which comes from the hour of the day at 52 degrees latitude. Clouds pull the colours toward grey. |
| Light | One sun plus an ambient term, per vertex. The sun colour reddens near the horizon. |
| Shadows | A blob under each tree within 90 m and a patch under the car that follows the ground. Both are shade triangles that darken what is below them. There are no cast shadows from terrain or buildings. |
| Rain, snow, wet | Rain draws slanted streaks over the image. Wet asphalt darkens and gains a faint sky reflection. Snow whitens ground above the snow line. |
| Adaptive resolution | The internal size is the full framebuffer by default. The scaler is a safety net. It steps through 0.65, 0.8 and 1.0 when the smoothed frame time stays over 115 percent of the 16.7 ms budget for 30 frames (two levels at once over 170 percent), never goes below 0.65 by itself, and waits 120 frames after a step down (600 before stepping back up). The N and M keys reach 0.5. See section 9. |

## 5. Measurements

Machine: Apple M4 Max, 14 cores, 14 worker threads. The machine was busy with other work during
every measurement here, with a load average between 30 and 50 on 14 cores, so wall times are higher
than an idle machine would give. Times are the mean of 40 frames after 12 warm-up frames.

### Frame time of the real world

`flow run tests/world/bench_render.flow`. Views: 0 is the long straight (5026 objects), 1 is a forest
hillside (1513), 2 is the aerial view (185). Times in ms. Transform includes the band index.

| Size | View | Frame | Scene | Transform | Raster | Resolve | Triangles | Chunks |
|---|---|---|---|---|---|---|---|---|
| 480 x 300 | 0 | 1.77 | 0.40 | 0.60 | 0.58 | 0.19 | 39,799 | 142 |
| 960 x 600 | 0 | 2.58 | 0.43 | 0.64 | 1.16 | 0.34 | 55,710 | 142 |
| 1440 x 900 | 0 | 3.81 | 0.43 | 0.85 | 1.95 | 0.57 | 91,050 | 202 |
| 1920 x 1200 | 0 | 5.83 | 0.46 | 1.17 | 3.24 | 0.95 | 142,158 | 310 |
| 2880 x 1800 | 0 | 10.06 | 0.48 | 1.46 | 6.37 | 1.74 | 200,039 | 370 |
| 2880 x 1800 | 1 | 9.51 | 0.09 | 1.16 | 6.32 | 1.93 | 220,290 | 311 |
| 2880 x 1800 | 2 | 8.42 | 0.06 | 1.23 | 5.52 | 1.61 | 490,038 | 262 |

One thread takes 6.6 ms at 480 x 300, 19.8 ms at 1440 x 900 and 56 ms at 2880 x 1800 (the last
with triangles capped at 70,000). Fourteen threads give a speed up of 5 to 6 on a machine that is
busy, and 8 to 9 on the synthetic scene in section 1.

Native Retina size, 2880 x 1800, costs 10 ms, which is a frame rate above 60 with room for the
simulation (0.2 ms), the HUD and the present. The present cost in a real window was not measured.

Draw distance: with a 10 km far plane the farthest drawn chunk starts 8.7 km from the camera and
ends 11.6 km away (`test_frame_guard`). Terrain, trees as triangles to 1 km, and houses to the far
plane are drawn. The aerial view uses a 60 km far plane and shows all of the 16 km world.

Memory: a resident size of 135 MB after the whole benchmark including native resolution. The pools
are fixed: 11.8 MB of terrain chunks, 5.6 MB of object tiles, 63 MB of triangle records for 14
threads (reserved, touched as needed) and the image buffers.

### Optimisations

The profile at 2880 x 1800 (`sample` on a 500 frame loop) put the edge filter first, then the
triangle fill, the sky, the band loop and triangle emission. Because the machine was busy, each
change below was measured on one thread, where the time is steady. A band of 32 rows matches the
band height that 14 threads use. The scene is view 0 at 2880 x 1800. Times are ms for the whole frame.

| Change | Before | After | What moved |
|---|---|---|---|
| Per-band triangle index instead of every band scanning every record (bands of 32 rows) | 77.3 to 79.0 | 68.6 to 69.3 | raster 52 to 59 became 40 to 46 |
| Edge filter keeps three rows of luma and writes straight to the output | 67.4 | 63.5 to 68.6 | resolve 22.7 became 16.2 to 17.6, at one thread |
| Nearest-first item order | 66.0 | 63.9 | about 3 percent |
| Colour clamps removed from the fill loop, sky drawn after the geometry into uncovered pixels only | 67.4 | 66.9 | no measurable change in this view |

On 14 threads the same scene went from a frame mean of 12.4 ms to 10.1 ms at 2880 x 1800 and from
4.5 ms to 3.8 ms at 1440 x 900, with the resolve stage at 2880 x 1800 falling from 3.5 ms to 1.7 ms.
These two multi-thread figures come from two runs on a busy machine and carry a spread of 10 to 20
percent.

A later pass over the band stage, made on a machine whose load average was above 30 and where one
frame of the same build varied by 1.5, measured the CPU time of the band stage itself instead of the
frame, with the old and the new code run next to each other. Three changes: the depth of a band is
cleared with one memset, the class buffer is cleared once per band instead of a zero store from the
triangle loop for every pixel a triangle covers, and the x where each edge crosses a scanline is
stepped down the rows instead of divided per row. Paired medians of three runs each: 81.4 to 74.2 ms
at 2880 x 1800 on one thread (9 percent, rounds from 6 to 17) and 20.5 to 18.8 ms at 1440 x 900
(10 percent). The best frame of each run, which is the least load-sensitive wall figure, moved by
less than the spread.

The internal resolution of the drive app was then raised, and the state it was stuck in was measured
in the window first. A live run of 25,584 frames drew every frame at 0.298 of the window, 907 x 520 of
3024 x 1734, and never left that tier. Two causes. The grace that shields the controller from the
one-time cost of streaming and of populating the caches lasted 90 frames, and that burst runs to about
frame 175, so the emergency tiers were entered for a reason that had already gone. The last tier could
also fall to 900 pixels wide, which on this window is the 0.298 itself. The grace now covers 240
frames and the floor is 1200 pixels for every tier, so the emergency tiers differ in their effects and
not in how sharp the image is. Over 129 samples of a live run the scale held at 0.40 in all of them,
1210 x 694, with a median frame of 8.33 ms and a median 120.0 frames per second, 2 of the 129 samples
below 100. The band stage went from 1.48 ms to 2.13 ms for the 78 percent more pixels, and the present
stage from 3.45 ms to 2.21 ms, which is the vertical blank it waits for at 120 frames per second: the
extra pixels were paid for out of that wait rather than out of the frame. The machine was at load
average 115 on 14 cores throughout.

Two further changes to the controller were tried and removed. Raising the recovery threshold at the
last tier from 0.90 of the budget to 0.98 does let the controller leave the floor, but it then climbs
into the tiers that carry the full effect set and back down again: that run spent its time between
0.298 at 120 frames per second and 0.62 at 24 to 43 ms. Feeding the controller the unpaced render work
in place of the interval between frames is worse, because the render work does not see the GPU: that
run climbed to 0.62 and then to 1.00 while the frame fell to 15.6 frames per second.

Two further changes to the band stage were tried and removed. The detail pass was given a per band row
range, the first and the last row that received a detail class, so that it would not scan the rows of
sky and of ground beyond the detail range; at 1440 x 900 on one thread it measured 10.4 to 10.6 ms
either way, inside the noise of the paired runs.

A small band-stage change that did land: the detail pass is now skipped for a whole band when no
triangle of detail class 1 to 7 touched it. The pass already continued past every pixel whose class
was zero, so the image is unchanged; only the per-pixel class and depth tests of those bands are
avoided. The transparent overlay was given per row spans in
place of testing every pixel of the triangle's box; it moved pixels at span boundaries, and with a
one pixel margin it still measured no faster. `test_render` compares a Metal frame with a CPU frame
and allows one percent of the pixels to differ: that count swung between 742 and 2880 across eight
runs of the unmodified code on this machine, so it cannot judge a change of a few hundred boundary
pixels while other work holds the GPU.

A static split of the items over the threads was tried and removed. It balanced worse than the
atomic counter and raised the transform stage from 1.2 ms to 3.6 ms.

## 6. Tests

`tools/run_world_tests.sh` runs the seventeen programs in `tests/world/`.

| Test | What it checks |
|---|---|
| `test_determinism` | The generator gives the same bits twice. A chunk filled on eight threads equals a serial fill byte for byte. Five recorded heights hold. |
| `test_height_agreement` | 32,670 chunk vertices at levels 0 to 4 equal `wtHeight` (worst 1e-6 m), lake vertices sit at the water level, 729 packed normals match a direct difference, the vehicle terrain window equals `wtHeight` at its nodes and stays within 4 mm between them. |
| `test_seams` | See section 3. Also fails when the stitch is disabled. |
| `test_stream_budget` | 220 frames across 5 km with a pool of 400 chunks and 200 tiles. The resident counts never exceed the pools, no frame generates more than 24 chunks, 4965 chunks are evicted, and the process memory does not grow. |
| `test_road` | The straight, the grade near the start, the crown and banking formula at 150 points, the carriageway surface and width, the surface of each road. |
| `test_render` | A fixed view drawn on 1 and 8 threads: blue sky, dark grey road with a marking, grass, no dropped triangles, and no pixel differs between the thread counts by more than 2 in any channel (at most 1 percent may). |
| `test_frame_guard` | The median frame of the benchmark scene is under 40 ms. Chunks beyond 5 km are drawn. |
| `test_atmosphere`, `test_surface`, `test_gravity`, `test_vehicle_link` | The physics side, see `docs/world-interface.md`. |
| `test_polish_camera`, `test_polish_popin`, `test_polish_stream`, `test_polish_shimmer`, `test_polish_rest`, `test_polish_holes` | The camera, pop-in, streaming, rest and hole checks of section 9. |

A test that cannot fail proves nothing, so the seam test was run with the stitch disabled and failed
as it should.

## 7. Controls and commands

```
flow gfx apps/drive/world_demo.flow
```

| Control | Action |
|---|---|
| W, S, A, D or the arrows | throttle, brake, steer |
| R | reset to the start |
| C | camera: chase, hood, orbit, aerial |
| E | electric or combustion drive |
| Tab | ABS and traction control |
| T | next weather: clear, overcast, rain, storm, fog, snow |
| [ and ] | time of day, held to scrub |
| - and = | draw distance: 2, 4, 6, 10, 20 km |
| N and M | lower and raise the internal resolution cap |
| V | adaptive resolution on or off |
| H | debug panel |
| Esc | quit |

The window opens at the size of the visible frame of the main screen, less the title bar. Flow's gfx
API has no screen query, so `drive.windowsize` asks the system once with `osascript` (about 0.1 s).
To pick the size by hand, give it in points:

```
FLOW_WORLD_SIZE=1728x1080 flow gfx apps/drive/world_demo.flow
flow gfx apps/drive/world_demo.flow -- --size 1728x1080
```

The window can be resized with the mouse. The framebuffer follows it in device pixels. The gfx API
has no fullscreen call, so there is no fullscreen key. The green zoom button of the window enlarges it
to the visible frame.

The debug panel shows the frame time and its split, the internal and output size, the thread count,
triangles drawn and dropped, chunks drawn and resident, object instances and tiles, and the draw
distance. A software renderer has no draw calls, so triangles stand in for them.

The headless replay uses a road-following driver and a fixed script of weather, time of day and camera.
`docs/world/drive_world.gif` and the stills in `docs/world/` come from it:

```
FLOW_GFX_RECORD_SCALE=2 flow record apps/drive/world_demo_replay.flow --frames 240 --skip 5 --out build/world_frames
FLOW_GFX_RECORD_SCALE=2 flow record apps/drive/world_demo_replay.flow --frames 240 --out build/world_frames --gif docs/world/drive_world.gif --stride 3 --fps 10 --width 480
```

`FLOW_GFX_RECORD_SCALE=2` plays the part of a Retina backing scale, so the stills are 1440 x 900 pixels
from a 720 x 450 point window.

| Still | Scene |
|---|---|
| `still_straight.png` | The long straight toward distant hills |
| `still_wet.png` | Rain on the road, grip 0.75 |
| `still_gravel.png` | The gravel road through forest |
| `still_dusk.png` | Dusk on road 1 |
| `still_aerial.png` | The aerial view of the whole 16 km world |
| `still_snow.png` | Snow weather |
| `still_live_default.png` | The live example headless at its default window (1512 x 869 points, 3024 x 1738 pixels, Retina scale 2), half size. The panel was taken while other jobs ran, so the adaptive scaler had already stepped down to 0.65 |
| `still_live_panel_native.png` | The debug panel of that frame at native pixels |

## 8. Limits

What was not verified:

- A real window on a Retina display. The recorder plays the part of the display scale, and the
  window code path was run headless with the keyboard script and a framebuffer of 2880 x 1800. The
  cost of `gfx_present` and of the compositor is unknown. The adaptive resolution is driven by the
  time of the whole frame, present included, so it will react to that cost, but the thresholds were
  not tuned on a real display.
- The look of the HUD in the system font. The recorder draws a bitmap font that is wider than the
  system font, and the layout measures text rather than assuming widths.
- Frame times on an idle machine. Every number here was taken with a load average of 30 or more.

What is simplified:

- Roads in the mountains follow the ground, and some stretches exceed 10 percent grade. The first
  2 km around the start are under 1 percent.
- Trees are not culled by occlusion.
- Terrain does not cast shadows, and the sea and lakes do not reflect.
- The four wheels of the vehicle model share one tire, so the surface under them is averaged.
- The window of terrain given to the vehicle model refills in one frame, about 4 ms.
- The terrain colour is baked per vertex at the chunk's own resolution, so the 1 m ground has no
  texture detail finer than the vertex spacing.
- `libraries/vehicle-sim/src/vehicle` is being rewritten on another branch. `apps/drive/src/drive/worldlink.flow`,
  `apps/drive/src/drive/appworld.flow` and `libraries/ui/src/carvis/view.flow` use the vehicle modules that exist on this
  branch and are the only world files that import them.

## 9. Smooth camera, no pop-in, native resolution

The first version of the live example ran on a Retina MacBook with a small window, an internal
resolution of 0.8, a jerky camera and trees that appeared in the distance. This section records what
caused each, with the measurement, and what replaced it. The work was done headlessly with
`flow record` and the test programs below. Every number comes from a machine with a load average of
7 to 18 on 14 cores.

### 9a. The camera

Causes found in `driveview.flow`, in the order they matter.

1. The number of physics steps per frame. The step is 2 ms and a 60 Hz frame is 16.67 ms, so the
   loop ran 8 steps in some frames and 9 in others, and drew the latest state. The car then moved 0.48
   or 0.54 m a frame at 29 m/s. With a perfectly steady frame time the second difference of the
   camera position (the jerk, in metres per frame squared) was 0.0134 at its largest and 0.0092 rms.
   The look-at point, which sits 4 m ahead of the car and swings with the heading, had 0.062 and
   0.049.
2. The wall-clock frame time. The loop converted the measured frame time into steps. A frame time of
   16.7 ms plus up to 3 ms of noise and an extra 18 ms every 97th frame is what a loaded machine
   gives, and it moved the car by 0.09 m or more from frame to frame. The eye jerk rose to 0.166 at
   its largest and 0.0245 rms, the look-at point to 0.66 and 0.118.
3. No interpolation. The car and the camera followed the newest state, so they could only move in
   whole steps.
4. Filter constants per frame. The old chase camera moved the eye 28 percent of the way to its goal
   each frame. Its response therefore changed with the frame rate. At a steady 60 Hz it is smooth when
   its input is smooth (below), so this one is a latent fault. The judder came from items 1 to 3.
5. Adaptive resolution. It changed the internal size after six slow frames, which is a visible step
   in sharpness as well. It is dealt with in 9c.

`tests/world/test_polish_camera.flow` drives the real vehicle model with the road follower for 15
seconds and records the camera every frame. The jerk is taken over frames 480 to 899. The old pipeline
is the loop of the first version, with a copy of its camera. The mixed rows isolate the cause.

| Pipeline | Frame time | Eye jerk, largest | Eye jerk, rms | Look-at, largest | Look-at, rms |
|---|---|---|---|---|---|
| old | steady | 0.0134 | 0.0092 | 0.0616 | 0.0490 |
| old | noisy | 0.1662 | 0.0245 | 0.6620 | 0.1177 |
| new | steady | 0.0008 | 0.0004 | 0.0008 | 0.0004 |
| new | noisy | 0.0109 | 0.0015 | 0.0110 | 0.0015 |
| new stepping, old camera | steady | 0.0008 | 0.0004 | 0.0008 | 0.0004 |
| new stepping, old camera | noisy | 0.0045 | 0.0008 | 0.0108 | 0.0015 |
| old stepping, new camera on the raw frame time | steady | 0.0009 | 0.0004 | 0.0010 | 0.0004 |
| old stepping, new camera on the raw frame time | noisy | 0.6356 | 0.1128 | 0.6457 | 0.1137 |

At a steady frame time the stepping accounts for all of the judder. The old filter on an interpolated
pose is as smooth as the new camera. With noise, the quantisation and the frame time noise reach the
screen through either camera until the frame time is paced. The test fails when the new pipeline
exceeds 0.01 and 0.004 (steady) or 0.03 and 0.006 (noisy), and when the old pipeline does not exceed
them. Both directions hold.

What replaced it, in `drive.pacing`, `carvis.interp`, `drive.chasecam` and `wssStep`:

- Frame pacing. The raw frame time goes into a slow running mean (rate 0.02). The paced time is that
  mean plus a correction of at most 1.5 percent that pulls the paced clock back to the wall clock.
  A frame over 100 ms is a hitch: the paced time is the mean and the lost time is dropped, so a stall
  never becomes a burst of physics steps. The accumulator cuts the paced time into 2 ms steps, caps a
  frame at 12 steps and keeps the remainder.
- Interpolation. `wssStep` returns the state before the last step. The car is drawn at the pose a
  fraction alpha of the way from that state to the new one, with the position, steer and corner
  heights blended linearly and the orientation by spherical linear interpolation.
- The camera. The eye, the look-at point and the heading each follow their goal with a critically
  damped spring solved in closed form, so the response depends on elapsed time alone.
  The eye rates are 6 per second horizontally and 3.5 vertically, the look-at point 9 and 4, the
  heading 4. The car's velocity is fed forward so the eye keeps its 7 m distance at speed, and a
  low-passed vertical speed does the same on a slope. The eye is kept above the ground with a smooth
  maximum. A jump of more than 40 m snaps the camera.
- The orbit camera uses the interpolated time. The hood camera is attached to the interpolated pose
  and is not smoothed, so pitch and heave of the chassis show in it.

### 9b. Pop-in

Causes found in `objects.flow`, `raster.flow` and `stream.flow`.

1. A mesh was swapped for its impostor at 130 m in one frame.
2. The impostors ended at 1000 m with a hard cut. At a view of about 1.1 km the tree is 10 pixels
   tall at 1440 x 900, so the cut shows. The fog at that distance is 10 percent in clear weather.
3. Beyond 550 m a tile drew every second tree at 1.41 times the size, switching the whole tile at
   once.
4. A fault found on the way: a radius of 1600 m needs 554 tiles of objects and the pool held 520, so
   tiles were evicted and rebuilt while still in range. The pool is now 1000 slots (10.7 MB).
5. The terrain level of detail used a bare threshold. A node at its split distance flipped between its
   coarse and fine form with every small movement of the camera.
6. Chunks missing from the pool were drawn as their coarser ancestor and replaced when they were
   generated.
7. The end of the drawn terrain was visible in clear weather, because the fog there is 67 percent.

`tests/world/test_polish_popin.flow` flies a camera down the straight at 60 m/s for 240 frames, and
the renderer logs every object it draws with an id, its representation, its opacity and its height in
pixels (`rr_log_enable`). A pop is an object of at least 2 pixels, away from the edge of the view,
whose opacity differs by more than 0.25 from the frame before. A mesh replaced by an impostor counts
twice, once for each. `tests/world/test_polish_stream.flow` measures the terrain.

| Check | Old | New |
|---|---|---|
| Pops in 240 frames (appearing, disappearing) | 2639 (2156, 483) | 0 (0, 0) |
| Most pops in one frame | 196 | 0 |
| Objects drawn in the busiest frame | 5046 | 10,214 |
| Level-of-detail flips in 150 frames at a split distance | 150 | 0 |
| Frames with stand-in chunks, 170 frames at 200 m/s, quality 4.2, 24 generations a frame | 53 (387 chunks) | 4 (24 chunks) |

The old column is the first version with the same logging added (impostor radius 1000, 520 tiles).
With a radius of 1600 and the old fade-less drawing and 520 tiles the same flight gave 6343 pops. The
turn on the spot at 60 degrees a second drew no stand-in chunks before the fix, with 24 generations a
frame, and none after. The four frames that remain in the new column need more than 24 chunks at once
at the edge of the prefetch reach. The test allows 8.

What replaced it:

- A screen-door fade. Each opaque triangle record carries a fade word. The rasteriser keeps a pixel
  when an 8 x 8 Bayer index of its position is below the threshold, or at or above it for the inverted
  pattern. The fade costs one branch per pixel in a triangle that is not opaque.
- Mesh to impostor. Between 110 m and 150 m the mesh fades out and the impostor fades in with the
  inverted pattern, so the two share the pixels without overlap. A mesh-only item (a post or a house)
  fades out over the last 15 percent of its range.
- The far edge. Impostors are opaque to 80 percent of their range and fade out to it. The range is
  1600 m (1100 m with a draw distance under 4 km).
- Thinning. From half to 62 percent of the range every second impostor fades out while the others
  grow by the square root of two, which keeps the density and has no step.
- Small impostors. An impostor under 1.6 pixels wide is drawn that wide with the opacity scaled by the
  area ratio, so a far tree does not blink as it crosses pixel centres.
- Hysteresis. A quadtree node that was split in the last frame stays split until the camera is 10
  percent beyond the split distance, and an unsplit node splits at 95 percent of it.
- Prefetch. The live loop gives the stream the car's velocity. The stream descends the quadtree
  around three points on the way ahead (a third, two thirds and all of 1.2 s of travel, at most 400 m),
  with no frustum test, 1.5 km of reach and the widest split distance, and generates what is missing
  after the visible chunks. Chunks that only the prefetch wants are not protected from eviction. The
  first version protected them, and at the native quality factor they filled the 900 slots and left
  the visible chunks without one, which drew the nearest terrain as a coarse ancestor.
- Haze. `rr_set_haze` raises the fog to full strength between 62 percent of the far distance and the
  far distance, in any weather. Terrain at the far edge has the horizon colour.

### 9c. Window and resolution

The window was 1440 x 900 points. It now opens at the visible frame of the main screen, less the title
bar. On the test machine `osascript` reports 1512 x 899 points at scale 2, so the window is
1512 x 869 points and the framebuffer 3024 x 1738 pixels. The internal resolution is the full
framebuffer. The frame cost at the live settings (`tests/world/bench_polish_native.flow`, 60 frames
after 20, a camera moving 0.7 m a frame, 14 threads):

| Size | Median frame, ms | Slowest of 60, ms |
|---|---|---|
| 1440 x 900 | 7.7 | 10.0 |
| 2880 x 1800 | 10.8 | 18.4 |
| 3024 x 1742 | 11.9 | 35.1 |

The debug panel (H) now shows the window size in points, the output and internal size in pixels, the
display scale, the resolution scale and whether the scaler is on, the frame time and its split, the
frame time jitter (standard deviation over the last 120 frames), the slowest frame in that window,
the number of hitches, the draw distance and the tree distance.

The adaptive scaler is described in section 4. The first two seconds of a run never change the level,
because they hold the frames that fill the chunk pool. A frame counts for at most three budgets in
the smoothed time.

### 9d. Distance quality

The shimmer test (`tests/world/test_polish_shimmer.flow`) turns the camera a quarter of a pixel per
frame at 480 x 270 and counts, in a band around the horizon, the pixels that jump by more than 32 of
255 and return to their old value in the next frame. A moving edge does not return, so what is counted
is blinking. The old code gave 1.01 blinks per 10,000 pixels and the new code 0.95. Neither shimmers
visibly, and the test is a guard at 3.0. A count of all jumps, including moving silhouettes, was 29.4
per 10,000 for both.

The HUD is drawn after the edge filter, on the framebuffer, so the filter does not touch it. On a
3024 x 1742 frame the top row of the HUD bar steps from the scene colour (40, 40, 44) to the bar colour
(12, 15, 22) in one pixel, and a 200 x 184 pixel patch of empty bar is exactly the bar colour.

### 9e. Faults found when the first version was run in a window

The first version of this branch was run live and three faults were reported: the terrain
disappeared, the camera moved forward on its own, and it was slow. Each was reproduced headlessly
before it was changed.

Terrain. In that version the chunks that only the prefetch wanted were protected from eviction.
At the native quality factor (4.2) the three prefetch descents asked for more chunks than the 900
slots of the pool could hold with the visible ones, so visible chunks could not get a slot and the
nearest ground was drawn as a coarse ancestor. `tests/world/test_polish_holes.flow` drives the
road follower for 6000 frames (100 s, 2915 m, the straight and the first bends) with the live
settings and checks, every frame, 25 to 40 sample points on a fan in front of the camera against
the drawn chunks (214,276 samples), the share of sky-blue pixels in the rows well below the
horizon, and the number of stand-in chunks. With the fault restored the drive drew 42,830
stand-in chunk-frames. With the fix it draws 60. No sample was ever uncovered and no sky showed
below the horizon in either build, because the ancestor covers the ground, so a literal hole
was not reproduced. The test fails above 600 stand-in chunk-frames. A second fault in the same
code: the prefetch set was larger than the free part of the pool, so every frame generated the
full budget of 24 chunks and evicted the chunks it had just made. A prefetched chunk now takes a
free slot or one unused for 90 frames. At 3024 x 1738 the chunks generated per frame fell from 24
to 4.8.

Camera at rest. `tests/world/test_polish_rest.flow` runs the window's frame loop
(`drive.appframe`, shared with the window) with no keys for 3600 frames, with steady and with noisy
frame times. The car moved 0.26 mm and the eye stayed 7.000 m behind it, 2.463 m above it and 0 m
to the side, within 0.000002 m. At a constant 20 m/s the eye sat 6.668 m behind the car, within
0.001 m, and never ahead of it. So neither the interpolation nor the spring creeps. What did move
the car on its own was a key press: after W is held for 3 s the car coasted 358 m and still moved
at 2.7 m/s 57 s later. That is the rolling resistance of the vehicle model, and it is the same on
the main branch. With no pedal pressed the session now applies a brake of 0.06, about 0.6 m/s
squared, which is a light engine brake. The same release leaves the car 29 m further on and
stopped. The test checks both.

CPU time. `tests/world/bench_polish_loop.flow` runs the live loop without a window and prints
process CPU time per frame. A sample of a 5 s run at 3024 x 1738 put the time here, in samples:
`rr_band_tri` 13146, `rr_sky_band` 7210, `rr_fxaa_rows` 5542, `rr_emit` 1473, `rr_lit` 843. The sky
evaluated a view direction with four square roots and divisions at every uncovered pixel, so it
is now evaluated on a grid of 4 pixels and interpolated, except within 2.5 degrees of the sun, where
every pixel is evaluated. The sky then took 1941 samples, 73 percent fewer. The images are the same: the
frames of the replay without text differ by at most 1 in a channel. Mean CPU time per frame at
3024 x 1738 went from 152 ms to 129 ms with the prefetch limit and to 118 ms with the sky. The
wall time per frame at that size went from 22.9 ms to 17.1 ms after the prefetch limit and was
25 ms in a later run. The machine had a load average of 30 to 45 during the later runs, so
the wall times carry a spread of 50 percent and the CPU figures, which also include the
spinning of 14 worker threads, are the better guide. The adaptive scaler was made quicker: it now steps
down after 30 slow frames and waits 120 frames after a step, so a window on a busy machine
reaches a playable resolution in a few seconds.

### 9f. What could not be measured

- A real window. The recorder stands in for the display scale, and its frame loop runs flat out on a
  virtual clock. The cost of `gfx_present` and of the compositor on a Retina panel is not in the table
  above, and the paced clock has only been run against synthetic noise.
- The adaptive thresholds on a quiet machine. The thresholds follow the 16.7 ms budget and were
  checked for warm-up and stability in the recorder. They have not met the frame times of a real window.
- Feel. The spring rates were chosen with the jerk measure and by looking at stills. Nobody has driven
  the new camera in a window.
- A 120 Hz display. The loop is paced to 60 Hz.
- Fullscreen. The gfx API has no call for it.

## 10. Terrain, trees, sky, water and roads

The world was rebuilt after the first live run. See `docs/nature.md` for the height function, the sky and time of day, the branching trees, the road ribbon and furniture, the water, the frame counter, the interface for the integration and the measurements.
