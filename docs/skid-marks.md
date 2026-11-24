# Skid marks

Modules in `libraries/game-engine/src/skid` (prefix `skid_`): `skid_rec` (recorder and ring buffer), `skid_draw` (culling, fading, quads),
`skid_rr` (adapter for `render.raster`) and `skid_r3d` (adapter for `stdlib/render3d.flow`). Tests are in `tests/skid`.
The friction model that drives it is described in [tire-friction.md](tire-friction.md).

![Braking](media/skid_brake_still.png)
![Handbrake turn](media/skid_handbrake_still.png)
![Donut on asphalt](media/skid_donut_still.png)
![Donut on gravel](media/skid_donut_gravel_still.png)

The animations are `media/skid_brake.gif`, `skid_handbrake.gif`, `skid_donut.gif` and `skid_donut_gravel.gif`.

## Recorder

```
let b: ptr<SkidBuf> = skid_new(40000)
skid_sample(b, SkidSample { wheel, contact, x, y, z, slopeX, slopeZ, halfWidth, slipPower, slipSpeed,
                            speed, temperature, markKind, surface, sinkage, time }, strength)
```

Call it once per wheel and physics step. `slipPower`, `slipSpeed`, `temperature` and `sinkage` come from `FricOut`,
`halfWidth` is half the contact patch width (0.092 m for the 205 mm tire, 0.45 of the width), `slopeX` and `slopeZ` are
the height gradient of the ground at the contact (`wtSlopeX`, `wtSlopeZ`), `y` is the ground height (`wtHeight`), and
`markKind` and `strength` come from the surface table (`fric_surface(id).markKind`, `.markStrength`).

**Intensity.** `q = P / max(v, 1)` is the slip power per metre of travel in J/m. On hard ground a rubber mark starts
above 500 J/m with a slip speed of at least 1 m/s, `I = 1 - exp(-(q - 500) / 1500)`, and the temperature of the tire
scales it from 0.75 (cold) to 1.0 (100 C). On loose ground a deformation track starts at 150 J/m and 0.8 m/s,
`I = 1 - exp(-(q - 150) / 800)`, and a wheel that sinks 6 cm or more leaves a rolling track of 0.35. The constants are
assumptions, set so that a wheel near the ABS threshold leaves a faint mark and a locked wheel a dark one. They are not
fitted to measured marks.

**Ribbons.** A ribbon is a chain of points per wheel. It opens at `I >= 0.08` and closes at `I < 0.04`. It also closes
when the wheel loses contact, when the surface changes, after a jump of more than 3 m or a gap of more than 0.25 s. A point
is added every 0.10 m of travel. Points on a straight run (heading change under 1 degree, height within 2 cm of the
line, intensity within 0.1, under 1 m long) are merged into one segment. Normals at the joints are averaged, so a
curved ribbon has no gaps.

**Ring buffer.** One ring of 40000 points in plain arrays. Each point has a serial number and a link to the previous
point of its ribbon with the serial that link saw. A segment is valid when the linked slot still holds that serial. The
oldest point is overwritten when the ring is full and the ribbon is cut there without a search. Marks fade with age
from 120 s to 600 s (`SkidView.ageStart`, `ageEnd`).

## Drawing

```
let d: ptr<SkidDraw> = skid_draw_new(2500, 40000)
let v: SkidView = skid_view(camX, camY, camZ, dirX, dirY, dirZ, fovyRad, aspect, far, now)
skid_collect(b, d, v)
skid_submit_rr(d)                       // after wscBegin or rr_begin, before wscFinish or rr_render
skid_submit_r3d(d, vp, camX, camZ, gr, gg, gb)   // render3d: ground colour for the blend
```

`skid_collect` culls with a sphere around each segment (distance, behind the camera, frustum), fades by age and
distance (distance fade from 0.55 to 1.0 of `far`), drops segments with alpha under 0.02, keeps the nearest
`maxSeg` (2500) by a histogram of the distance, and writes quads. Corner heights are `y + gx dx + gz dz + lift` with the
slope stored at the point and `lift = 0.02 + 0.001 d` metres. The ribbon follows the stored heights of its points.

`skid_rr` submits rubber as shade soups (mode 1 of `rr_add_soup`, which multiplies the colour under the triangle by
the red byte of the first vertex: a dark quad is an alpha blend without a texture) and loose ground tracks as opaque
soups with a darker groove over 0.8 of the half width and a lighter berm on each side. The depth test of
`render.raster` accepts a shade triangle within 0.5 percent of the stored depth, so a lift of a few centimetres is
enough at any distance. The number of shade triangles per thread is limited to 6000 by `RR_OVCAP`, which is why the
default `maxSeg` of 2500 (5000 triangles) is the largest safe value on one thread. Chunks of 256 segments are
separate soup items so they spread over the threads. `skid_r3d` draws with `r3d_tri` and a flat colour, because
render3d has no blended triangles. The caller gives the ground colour.

## Tests

`tests/skid/skid_test_rec.flow`, `skid_test_draw.flow` and `skid_test_r3d.flow`. Run `tools/run_friction_tests.sh skid`.

| Test | Quantity | Reference | Result |
|---|---|---|---|
| rec | braking from 100 km/h, wheels locked: stop distance | | 52.47 m |
| rec | length of the mark of a front wheel | 51.20 m from lock-up to 1 m/s | 52.13 m (1.8 %) |
| rec | ribbons per wheel | 1 | 1 |
| rec | mean intensity of the mark (tires from 20 C) | above 0.5 | 0.62 |
| rec | quad width | 2 x 0.09225 m | 0.1845 m |
| rec | handbrake turn: chord deviation of the four marks | rear above 0.5 m | 1.06, 0.92, 1.70, 2.83 m over 35 to 42 m |
| rec | handbrake turn: largest turn between segments of the rear mark | below 0.35 rad | 0.034 rad |
| rec | wheel in the air from 10 m to 15 m | 2 ribbons, none across the gap | 2, 0 |
| rec | ring of 1000, 5000 points written | 1000 points, 999 segments | 1000, 999 |
| rec | segments found in the recycled ring | 999 | 999 |
| rec | four wheels interleaved in a ring of 1000 | 996 to 999 segments | 996 |
| rec | fade: seen 600 s after the last sample | 0 drawn | 0 |
| rec | fade: mean alpha at 360 s over alpha at 0 s | below 0.7 | 0.47 |
| rec | hill of the world, slope 0.35 at (3620, 1740): deviation of the quad corners from surface + lift | below 0.03 m | 1.2 mm |
| rec | lowest corner above the world surface | above 0 | 28.7 mm |
| rec | intensity at q = 600, 1500, 4000, 8000 J/m, hot rubber | | 0.055, 0.41, 0.77, 0.84 |
| draw | 40000 stored points, 39960 segments, 1440 x 900, 14 threads | collect below 2 ms, cost of the marks below 5 ms | 0.41 ms and 0.39 ms |
| r3d | ground luminance 381, darkest pixel under a ribbon | below half of the ground | 108, ground away from the ribbon unchanged |

In the draw test 32358 segments were visible and the nearest 2373 were drawn (the limit is 2500 per frame, the
remainder are farther than the cut). No triangle was dropped. The cost of the marks is the difference between a frame
with and a frame without them, measured over 50 frames after 10 warm-up frames on an Apple M4 Max with other work
running on the machine. The scan of 40000 segments is linear. A spatial grid was not needed, so none was added.

## What the images show

- Braking. Two dark lines per axle begin at lock-up and run behind the car. In a 720 pixel frame each line is about two
  pixels thick at 13 m, which fits a 0.18 m patch seen from a camera 4.5 m high at a shallow angle. The lines are straight and
  stop where the speed falls under 1 m/s.
- Handbrake turn. The rear marks form an S curve while the car rotates. The aerial camera is high, so the marks look faint. The car ends far from the marks because it keeps
  its speed after the handbrake is released.
- Donut on asphalt. The marks are arcs that cross each other. The car does not settle on a circle in this
  scenario, because throttle and steering are fixed and the rear traction oscillates. The marks follow the path of the
  wheels, and the path itself is untidy.
- Donut on gravel. With the soil model the car holds a circle of about 5 m radius. The tracks are a light groove with
  lighter berms on tan ground. They read as lines more than as ruts, because the groove is a flat colour over the
  flat checkered ground.
- The ground is a flat checkerboard from `fric_view.flow`. The terrain following is tested on the world heightfield
  and does not appear in the images.

## Limits

- Marks are quads with a flat colour. There is no texture, no mark of the tread pattern and no smoke or dust.
- A shade triangle darkens every colour under it by the same factor, so a mark cannot tint the ground. Tracks on
  loose ground are therefore opaque.
- Quad corners use a linear height model with the slope at the point. On a ridge sharper than the segment length the
  corners may lie a few centimetres off the surface. The lift covers that.
- The ring holds 40000 points. A long straight mark costs one point per metre, a curved one up to ten per metre.
- All intensity constants are assumptions. The age fade uses the simulation time given to `skid_view`.
- The renderer draws at most 2500 segments per frame (the nearest). A frame with 3000 or more candidate segments
  in view loses the farthest.

## Commands

```
tools/run_friction_tests.sh skid
FLOW_GFX_RECORD_SCALE=1 flow record examples/friction/skid_view_brake.flow --frames 300 --out build/skid_brake --gif docs/media/skid_brake.gif --stride 3 --fps 10 --width 480
```

The other cases use `skid_view_handbrake.flow` (200 frames), `skid_view_donut.flow` and `skid_view_donut_gravel.flow`
(400 frames each). Delete `build/skid_*` afterwards, the raw frames take 280 MB each.
