# Realism effects

The effects in `libraries/game-engine/src/fx` draw what the world renderer leaves out around the car: cast shadows, a cockpit with mirrors,
particles, weather on the road, lights at night, a post pass and details on the car. They run on the CPU, on the image
that `render.raster` produces, and they add four modules to a program.

![contact sheet](media/fx/fx_before_after.jpg)

Left column: the same run with `FX_OFF=1`. Right column: effects on. Rows: launch, gravel slide, rain, night in a town,
barrier scrape, cockpit at low sun.

| # | Effect | Where | Test |
|---|---|---|---|
| 1 | Cast shadows: car, trees, rocks, posts, houses, terrain | `fx.fxcore` | `fx_test_shadow`, `fx_test_shadowpix` |
| 2 | Cockpit, mirrors, five cameras, field of view, shake | `fx.fxframe` | `fx_test_cockpit` |
| 3 | Particles: tyre smoke, dust, mud, spray, snow spray, exhaust, sparks, debris, brake dust | `fx.fxparts` | `fx_test_particles` |
| 4 | Rain, snow, wet road, puddles, windscreen drops, wipers, grip | `fx.fxcore`, `fx.fxparts`, `fx.fxframe` | `fx_test_weather` |
| 5 | Head lamps, brake lights, lamps and windows at night, haze cones | `fx.fxcore`, `fx.fxframe` | `fx_test_light`, `fx_test_car` |
| 6 | Post: exposure, bloom, glare, dirt, motion blur, vignette, grade, grain | `fx.fxpost` | `fx_test_post` |
| 7 | Car details: dirt, wheel blur and squash, disc glow, plates, flames | `fx.fxframe` | `fx_test_car` |
| 8 | Scripted run, stills, GIFs, cost table | `examples/fx/fx_showcase.flow`, `tests/fx/fx_bench.flow` | |

## Files and modules

| Module | Contents |
|---|---|
| `fx.fxcore` | `FxConfig`, `FxIn`, the light of the clock, shadow maps and the terrain ring, the lights list, puddles and grip, the scene pass |
| `fx.fxparts` | the particle pool, the emitters, billboards, rain, snow and splashes |
| `fx.fxpost` | the post pass |
| `fx.fxframe` | the frame sequence, cameras, interior, mirrors, windscreen, car details, key map, audio parameters |

Four modules, as asked. They import only modules that a driving program already holds (`render.raster`, `world.terrain`,
`world.objects`, `world.road`, `world.weather`, `world.atmosphere`, `world.interface`, `world.surface`). Nothing in
`libraries/game-engine/src/fx` imports `libraries/vehicle-sim/src/vehicle`, `apps/drive/src/drive` or `libraries/ui/src/hud`, so the vehicle code can change under it. The showcase fills `FxIn` from
the drive session in about 90 lines of its own.

The showcase imports 105 modules by count of files, below the limit of 128. `drive_pro` imports 107, so a program like it gains
four. Compiler problem 1 below matters in that range.

One edit outside the owned directories: `libraries/game-engine/src/render/raster.flow` gets four small read accessors (`rr_depth_ptr`, `rr_fog_ptr`,
`rr_fog_entries`, `rr_env`), placed after `rr_color_ptr`. They return pointers and copy statics, and change no behaviour. The
effects need the depth buffer, the fog table, the camera basis, the light and the sky colours of the frame that was just drawn.
`flow.toml` gets the line `fx = "libraries/game-engine/src/fx"`.

## The call sequence

```
fx_open(5120, 2880)                                   once, after wscInit
cfg = fx_config_new()   fi = fx_in_new()

per frame
    fill fi from the vehicle (see FxIn)
    fx_set_chase(eye, direction)                      the chase camera of drive.chasecam, when cfg.cam is 0
    fx_frame_begin(cfg, fi)                           light, camera, lights, shadow maps, particles, windscreen
    fx_shadow_box(...)                                shadow casters of the program (barriers, its own objects)

    n = fx_mirror_count(cfg)                          3 in the cockpit view, else 0
    for each k < n:
        m = fx_mirror_id(k)
        fx_mirror_begin(m, fi, outputWidth)
        wscSetDetail(0.7, 3000, 60, 600)
        wscBegin(fx_mirror_cam(m, 0..5), fx_mirror_fov(m), hours, 6, 2)
        fx_mirror_end(m)

    rr_set_size(w, h)
    wscSetDetail(...)
    wscBegin(fx_cam(0..5), fx_fov(), hours, ...)      the camera of the effects replaces the program's own
    draw the car (skip the body in the cockpit view), barriers, skid marks
    fx_draw_car(cfg, fi)                              lamps, plates, disc glow, dust, driver
    fx_draw_world(cfg, fi)                            street lamps and lit windows
    fx_frame_end(cfg, fi, ow, oh)                     replaces wscFinish
    HUD at the device pixel size, then gfx_blit_rgb
```

`fx_frame_end` calls `rr_render`, the scene pass, the particles, the interior, the post pass and `rr_resolve`. It does what
`wscFinish` does, minus the old rain streaks, which the precipitation here replaces. The HUD is drawn by the caller after it,
so no effect touches it.

What a live example changes:

1. Replace the camera call and `wscFinish` as above, and add the mirror loop.
2. Fill `FxIn` each frame. `examples/fx/fx_showcase.flow` has the function `fillIn`.
3. Set `session.gripOverride = fx_grip_at(x, z)` each frame, so puddles reach the tyres. The surface id still comes from
   `world_surface_at`.
4. Give the car renderer the dirt weight (`fx_dirt_weight`) and the wheel data (`fx_wheel_visual`, `fx_disc_glow`), or leave
   them out. Without them the sills strips of `fx_draw_car` still show dirt.
5. Pass key presses to `fx_key(cfg, code)`. The key H was the debug panel of drive_pro and is now the high beam.
6. Give the shadow maps the program's own objects with `fx_shadow_box`.

## Configuration

`FxConfig` is one struct of integers and four doubles. `fx_config_default` gives the values in the second column.

| Field | Default | Meaning |
|---|---|---|
| `master` | 1 | 0 draws nothing and `fx_frame_end` only renders and resolves |
| `shadows` | 1 | shadow maps and the terrain ring |
| `particles` | 1 | the pool and its emitters |
| `precip` | 1 | rain streaks, splashes and snowfall |
| `wet` | 1 | wet road reflections and puddles |
| `lights` | 1 | the lights list, street lamps, windows, haze |
| `headlights` | 1 | 0 off, 1 low beam, 2 high beam |
| `auto_lights` | 1 | with `headlights` 1, lamps switch on when it is dark, foggy or raining hard |
| `fog_lights` | 0 | fog lamps |
| `indicator` | 0 | 1 left, 2 right, 3 hazard, blinking at 1.5 Hz |
| `mirrors` | 1 | rear view and side mirrors in the cockpit view |
| `wipers` | 3 | 0 off, 1 slow, 2 fast, 3 automatic from the rain |
| `cam` | 0 | 0 chase, 1 hood, 2 bumper, 3 cockpit, 4 orbit |
| `shake` | 1 | camera shake |
| `headbob` | 0 | head bob, off by default |
| `speed_fov` | 1 | field of view opens with speed |
| `post` | 1 | the post pass as a whole |
| `bloom`, `vignette`, `motion_blur`, `flare`, `dirt_lens`, `auto_exposure`, `tone_map` | 1 | stages of the post pass |
| `grain` | 0 | film grain, off by default |
| `grade` | 0 | 0 neutral, 1 warm, 2 cold |
| `car_details` | 61 | bit mask: 1 lamp quads, 2 driver, 4 exhaust flames, 8 plates, 16 disc glow, 32 dirt strips |
| `particle_cap` | 2600 | pool size, at most 4096 |
| `seed` | 12345 | reserved for callers that reseed the pool with `fx_particles_reset` |
| `fov_base` | 62 | vertical field of view in degrees for the chase camera |
| `exposure_bias` | 0 | in stops |
| `bloom_strength` | 0.55 | |
| `shadow_distance` | 110 | distance in metres at which object shadows are gone |

`FxIn` is what the vehicle gives each frame. Positions are world metres with y up. `f`, `u`, `r` are the body axes (forward, up,
right) in world coordinates. The four wheels are front left, front right, rear left, rear right.

| Fields | Meaning |
|---|---|
| `dt`, `time`, `hours` | frame time, clock in s, hour of the day 0 to 24 |
| `px py pz`, `fx fy fz`, `ux uy uz`, `rx ry rz` | centre of mass and body axes |
| `vx vy vz`, `speed` | velocity and forward speed |
| `steer`, `wheel_angle` | road wheel angle and steering wheel angle in radians, positive to the left |
| `throttle`, `brake`, `reverse`, `rpm`, `handbrake` | pedals and engine |
| `surface` | surface id of the world (`world.surface`) under the car |
| `hubNx hubNy hubNz` | wheel centres |
| `slipN`, `slipvN` | slip power in W and sliding speed in m/s of each tyre (`HvWheel.slipPower`) |
| `spinN`, `travelN`, `loadN`, `discN` | spin angle, suspension travel, vertical load in N, disc temperature in C |
| `contact`, `cx cy cz`, `cnx cnz`, `impact_speed` | a barrier contact, its point and normal, and the impact speed |
| `roughness` | 0 to 1, drives camera shake |
| `wheel_radius` | 0.31 |

## Keyboard map

`fx_key(cfg, code)` takes the key numbers of `gfx_key_down` and returns 1 for a key it handled.

| Key | Action | Key | Action |
|---|---|---|---|
| H | high beam | 1 to 5 | cameras: chase, hood, bumper, cockpit, orbit |
| J | head lamps off or low | 6 | grade preset |
| U | fog lamps | 7 | motion blur |
| I or O | wipers off, slow, fast, automatic | 8 | film grain |
| K | shadows | 9 | glare and lens dirt |
| L | mirrors | 0 | head bob |
| P | particles | `,` `.` `/` | indicator left, right, hazard |
| B | post pass | F | all effects |

## Algorithms

### 1 Shadows

Three terms, each with the job it suits on a CPU rasteriser.

Casters near the camera go into an orthographic shadow map in the light frame, as in Williams (1978). Two cascades follow
Engel (2006): 30 m wide at 768 x 768 (3.9 cm texels) for the car and everything within 25 m, and 256 m wide at 1024 x 1024 (25 cm
texels) for trees and houses to 135 m. The maps are snapped to their texels in the light frame, so they do not shimmer when
the camera moves. Casters are boxes and cones rasterised into float depth: the car is two boxes and four wheels, a conifer
is a cone, a broadleaf tree three cones, a house a box with a roof box, a post a box. Objects come from `woQuery`, the same
list the collision pass reads. The pass does not need a geometry pass of its own: for each pixel it rebuilds the position from the
depth buffer and the camera basis, and the normal from the depth of the right and lower neighbours.

Receivers use a normal offset of 1.1 texels times the sine of the angle to the light, a slope scaled depth bias
`texel (0.5 + min(tan, 3)) + 1 cm`, and a percentage closer filter (Reeves, Salesin and Cook, 1987) of 4 x 4 taps with box
weights `1-f, 1, 1, f`, which moves smoothly with sub texel position. A pixel whose 8 neighbouring taps agree skips the filter. The
two cascades blend over the last 8 percent of the finer map. Object shadows fade out between 0.62 and 1.0 of `shadow_distance`.

Terrain shadows come from a ring of 128 x 128 cells of 8 m. Each cell marches the height function toward the light with steps
that grow by 22 percent from 5 m to 1800 m and keeps a soft lit fraction from the excess of the terrain over the ray, scaled by a
penumbra that grows with distance (horizon mapping, Max 1988, on a coarse grid). The ring is toroidal. A camera move computes
only the cells that enter. A light that moved more than a third of a degree makes every cell stale and they are refreshed nearest
first at up to 1500 cells a frame on all threads, while the old values keep being used. Beyond 62 to 92 percent of the half width
(about 320 to 470 m) the term fades to lit.

The shadow changes the colour by the ratio `(ambient + sun n.l s) / (ambient + sun n.l)` per channel, so a shadow keeps the blue of the
ambient light and a face that already turns from the sun shows no change. The fog is taken out of the colour first and put back.

By day the light is the sun. Below the horizon it is a full moon opposite the sun with a faint blue colour that adds
`albedo moon n.l s`, estimated from the pixel colour and the ambient term. The shadow direction is never lower than 6 degrees,
so shadows stay finite at dawn.

Measured:

| Check | Result |
|---|---|
| Pole of 6 m, shadow length against `h / tan(elevation)` at 15, 25, 35, 50, 70 degrees | errors 0.058, 0.033, 0.081, 0.065, 0.016 m |
| Distance from the foot of the pole to the first shadowed point (peter-panning) | 0.04 m |
| 2000 lit ground points on the lit side with any shadow (acne) | 0 |
| Wall of 8 x 6 m on the flat plain in the picture: pixels well inside the geometric shadow, still lit | 0 of 2668 |
| The same picture, pixels well outside, darkened | 0 of 122266 |
| The same check with the shadow pass off | 2668 of 2668 lit, so the check can fail |
| Car shadow, lit fraction under the car, 6 m aside, 8 m ahead | 0.000, 1.000, 1.000 |
| Car shadow centre, offset from the car along the line away from the light | 0.52 m |
| Light at noon, midnight (moon), dawn | y 0.743 sun, 0.469 moon, 0.200 |

### 2 Cameras, cockpit, mirrors

Five cameras. The chase camera is the one of `drive.chasecam`, passed to `fx_set_chase`, and the effects add the field of view and
the shake. The hood, bumper and cockpit eyes sit at fixed points of the body (1.05, 0.58), (2.2, -0.12) and (0.02, 0.62) metres from
the centre of mass. The orbit camera turns at 0.35 rad/s at 9 m. The head turns into a bend by 0.55 times the road wheel angle,
at most 8 degrees, with a time constant of 0.35 s.

The field of view is 62 degrees for the chase camera, 66 for the hood, 74 for the bumper, 72 for the cockpit and 56 for the orbit
camera, plus up to 12 degrees with speed (smoothstep from 12 to 60 m/s), smoothed with a time constant of 0.3 s. Measured in the
test: 62.1, 66.0, 73.9, 72.0 at 2 m/s and 73.6 at 55 m/s in the chase view.

Shake is a sum of three sines. Its position amplitude is `0.6 mm + 10 mm rough sp + 0.7 mm vib`, with `sp` the speed term of 1 to 25 m/s, `rough` the
`roughness` input and `vib` the engine speed over 6500 rpm. Engine vibration adds a sine at twice the crank frequency
(0.45 mm at most). In the test the eye height moves 14 mm over 2 s on a rough road at 30 m/s with shake on and not at all with
it off. Head bob is 12 mm at the step frequency and is off by default.

The interior is a list of 2D commands drawn over the image in bands on the render threads: roof lining, A pillars, dashboard,
instrument hood, a steering wheel as a tilted ring with three spokes, a hub and a 12 o'clock mark, and the mirror housings. The
wheel turns with `wheel_angle`. In the test the mark moves from x = 479 to 310 for 0.9 rad to the left and to 649 for 0.9 rad to the
right. The instrument cluster is the dial of the HUD module: call `hud_draw` with the chase layout after `fx_frame_end`. The dial
sits at the bottom centre inside the wheel, as in a car. The cockpit layout of the HUD draws a wheel of its own, so the
interior uses the chase layout.

Mirrors are renders of the scene behind the car at about 60 percent of their size on screen (rear view 3.2 : 1 at 20 percent of
the width, sides at 9 percent), with the horizontal flip applied when the image is kept. The cost cap (`fx_mirror_cap`, 3 ms)
raises the number of frames between updates when the renders take longer. In the test an object behind and to the left shows
on the left of the rear view mirror (mean x 21 of 115), the toggle gives 0 or 3 renders, and a cap of 0.1 us raises the skip to 3.

Wipers sweep two blades from 3 to 76 degrees with a period of 1.25 s (slow) or 0.72 s (fast). Drops spawn at
`rain (16 + 0.9 speed)` per second up to 170, run down when large, are pushed outward by the air at speed, dry away on a dry
screen, and vanish where a blade passes. A drop is drawn as a lens that shows the scene upside down.

### 3 Particles

The pool holds up to 4096 particles in separate arrays (positions in double precision, the rest in single). A dead particle is replaced
by the last one. The generator is a 32 bit xorshift seeded by `fx_particles_reset(seed)`. Each frame, horizontal velocity relaxes toward the wind
of `world.atmosphere` (`waWindXNow`, `waWindZNow` at 2 m) with the particle's drag, and vertical velocity toward `gravity / drag`, or falls freely when the drag
is small. Bouncing kinds (sparks, debris, mud) read `wtHeight`.

Emitters read `FxIn`. The slip intensity is the measure of the skid recorder: `q = P / max(v, 1)` in J/m, `I = 1 - exp(-(q - 500) / 1500)` above
500 J/m and 1 m/s on hard ground, `I = 1 - exp(-(q - 150) / 800)` above 150 J/m and 0.8 m/s on loose ground.

| Kind | When | Rate per wheel |
|---|---|---|
| Tyre smoke | hard ground, `I > 0` | `150 I` per s |
| Dust | gravel, dirt, sand, grass | `dusty (40 v / 25 + 160 I)` per s, `dusty` 1.0 gravel, 0.9 dirt, 1.0 sand, 0.3 grass |
| Mud | wet dirt or grass, wetness above 0.3 | `(w - 0.3)(6 v / 20 + 70 I)` |
| Spray | wet asphalt above 7 m/s | `(w - 0.2)(v - 6) 4.5 + 80 I` |
| Snow spray | snow above 4 m/s | `5 (v - 3) + 120 I` |
| Exhaust | engine above 400 rpm | `26 (0.5 + 2.2 cold + 0.35 chill)` per s, cold for the first 9 s, chill from the air temperature; a dark puff of `70 (dThrottle / dt)` on a tip-in |
| Sparks | `contact` | `260 + 45 v` per s, plus a flash |
| Debris | the first frame of a contact above 2 m/s | `12 + 3 v` pieces, and 16 dust puffs |
| Brake dust | braking, disc above 160 C | 12 per s on the front wheels |
| Flames | throttle lifted above 4200 rpm | 7 short emissive puffs |

Drawing. Visible particles are projected once and sorted back to front by a counting sort over 512 buckets of depth. Each thread
walks the whole list for its bands of rows, so every pixel has one writer and the blend order is the sort order. A sprite is a soft
disc with a cubic falloff, an irregular edge from a tiling noise, and an alpha that fades where it meets the depth buffer over half its size
(the soft particle of Lorach 2007). The colour is lit by the ambient and sun of the frame and fogged by depth. Sparks and
flames are added to the image. A budget of 1.4 million filled pixels per frame drops the farthest sprites first.

Rain, snow and splashes are not in the pool. They are placed by hash in a box of 44 x 30 x 44 m around the camera and recycled by wrapping.
Rain streaks follow the drop velocity relative to the camera, so they lean into the picture at speed. Up to 2300 streaks, 260 splash
rings on the ground and 2600 flakes.

Measured:

| Check | Result |
|---|---|
| Pool size 2600, 12000 spawns over 400 frames: largest pool, died, dropped | 2600, 3770, 5660; spawned = alive + died + dropped at every frame |
| Same seed twice, another seed | equal checksum, different checksum |
| Wind (6, 0) m/s, 3 s: mean displacement of 200 smoke particles | 13.8 m in x, 0 in z; with no wind 0 |
| Particles in 2 s on asphalt at 0, 4, 12, 30, 80 kW per wheel at 20 m/s | 0, 0, 76, 580, 1080 |
| Gravel dust in 2 s at 0 and 20 kW | 256, 1092 |
| Sprite pass at 1440 x 900 with 2600 particles at the cap, 1.4 million pixel budget | 1.0 ms best of 12 |

### 4 Weather and wet roads

Wetness comes from `world.weather`, the one setting the physics reads. The grip of a tyre follows it through the world surface
interface, which this module calls and does not change. `fx_grip_at(x, z)` is `world_surface_at(x, z).frictionScale` times
`1 - 0.30 puddle` on asphalt and `1 - 0.15 puddle` on a loose road.

A puddle is `smoothstep(0.80 - 0.34 w, +0.10, n + low)`, where `n` is value noise at 0.21 and 0.67 per metre and
`low = 25 (mean of four height samples at 2.5 m - height)` limited to -0.15 and 0.3. Low spots of the height function get
deeper water. Measured: coverage of the road 0, 7.3 and 22.5 percent at wetness 0, 0.65 and 1. Grip 1.000 dry, 0.753 wet outside a
puddle and 0.527 inside one.

Wet road drawing needs to know which pixels are road. Tiles of 8 pixels (12 above 2000 pixels wide) ask `wrNearest` for the
lateral offset and kind at their centre, and the result is interpolated bilinearly. A pixel counts as road when its tile does and its colour is grey. On such a pixel the reflection is
Schlick's Fresnel term (1994) with F0 = 0.02 times `0.24 + 0.76 puddle` times the wetness, mixing in the sky colour of the reflected
direction. A puddle above 0.25 traces 14 steps through the depth buffer along the reflected ray, as in McGuire and Mara (2014) but in view space, and
takes the colour of the first pixel it passes behind. Lights add streaks on wet ground: the reflected view direction against the
direction to each light, with an exponent of `14 + 300 puddle`. Measured: the far road (25 to 40 m) is 18 percent brighter with the wet pass
(45.2 to 53.6 luma), and the picture changes in 15883 pixels.

Snow cover grows during snow weather (full after 2 minutes, gone after 7) and whitens faces that look up in proportion to a noise,
on the ground and on objects. Measured: ground luma 45 to 190 at full cover.

Rain: 1050 items at 0.8 intensity change 1636 pixels at 640 x 400. Snow: 975 flakes.

Lightning is not implemented.

### 5 Night and lighting

The lights list holds up to 48 point and spot lights. Each pixel adds `albedo x light`, where the albedo is estimated from the
colour the renderer wrote divided by the ambient and sun term of that pixel, with the fog taken out. A light of intensity `I`
gives `I / (d^2 + core^2)` inside a window `(1 - (d/range)^2)^2`, times a spot cone between the outer and inner cosines, times
`0.3 + 0.7 sqrt(n.l)`, which keeps a road lit at grazing angles as real road surfaces are. Contributions are summed and compressed by
`1 / (1 + 0.22 max)`. Each light has a screen rectangle and a pixel visits only the lights whose rectangle holds it. Lights fade
with the day: the factor is `1 - smoothstep(-0.07, 0.26, sun elevation)`, and a light with a day share (brake, indicators) keeps part of its strength.

| Light | Intensity | Cone, range |
|---|---|---|
| Low beam, two | 230 | 24.5 / 10 degrees, 90 m, pitched 2.2 degrees down |
| High beam, two | 520 | 18 / 6 degrees, 140 m, pitched 0.2 degrees |
| Fog lamps, two | 260 | 38 / 18 degrees, 40 m |
| Brake lights, two | `0.5 + 0.9 brake` | point, 16 m |
| Tail lights, two | 0.5 | point, 7 m |
| Reverse, two | 4 | point, 9 m |
| Indicators | 3.6 | point, 7 m, 1.5 Hz |
| Street lamps, up to 12 | 150 | point, 24 m, 7 m high, every 36 m along asphalt roads in towns, alternating sides |

Beams in fog, rain or snow are drawn as inscatter: at a quarter of the resolution each pixel takes 8 samples along its view ray, up to 90 m or the
depth, inside each spot cone, weighted by a forward phase term and `1 / (d^2 + 30)`, scaled by a haze density of
`420 fog + 0.26 rain - 0.06`, and bilinearly upsampled. Below a density of 0.10 the pass is skipped.

Street lamp poles and heads and the lit windows of houses are soup triangles added by `fx_draw_world`: 3 windows on each wall of up to 70 houses within
200 m, switched on by hash with a probability of 0.55 (0.18 after 23:00 and before 05:00). Bloom of the post pass lifts every
bright light.

Measured by `fx_test_light` at 00:30 on the long straight: the gain of the road over the unlit road falls with distance, 7.5, 5.1, 2.8, 1.9 for bands starting at 8, 14, 24
and 36 m. In daylight the same lights change the road by 0.000. A red point light behind the camera raises the red of the road
by 20 levels (mean red 7 to 26). `fx_test_car`: the brake raises the mean red of the road behind the car from 14.6 to 33.5.

### 6 Post pass

All stages work on the image before `rr_resolve`, so the HUD that follows is unchanged.

| Stage | Method | Toggle |
|---|---|---|
| Auto exposure | log average luma of a 64 x 40 grid, target `(0.32 / L)^0.6` limited to 0.85 and 2.4, time constant 1.8 s darker to brighter, 0.6 s the other way (Reinhard et al. 2002 for the log average) | `auto_exposure` |
| Bloom | bright pass above luma 0.62 on 4 x 4 blocks, two box blurs of radius 4 at a quarter size, one of radius 3 at a sixteenth | `bloom` |
| Sun glare | the sun is tested at 25 depth samples around its pixel, a glow of 11 x 11 cells is added to the bloom source, five ghost discs sit along the line through the image centre | `flare` |
| Lens dirt | 16 blotches on a 64 x 64 tile, bilinear, multiplies the bloom by `1 + (0.4 + 3 sun) dirt` | `dirt_lens` |
| Motion blur | radial from the image centre, 4 taps, only outside 12 percent of the squared radius with a ramp, up to 5.5 percent of the radius at 55 m/s | `motion_blur` |
| Tone map | `0.6 + 0.4 (1 - exp(-(x - 0.6) / 0.4))` above 0.6, mid tones unchanged | `tone_map` |
| Vignette | `1 - 0.42 r^3` | `vignette` |
| Grade | neutral, warm (gain 1.07, 1.0, 0.89, saturation 1.08), cold (0.91, 0.99, 1.09, saturation 0.94) | `grade` |
| Grain | hash noise of amplitude 0.045 | `grain` |

Measured by `fx_test_post`: all toggles off leave the image unchanged; bloom adds 9 levels 14 px from a bright spot and 0 far
away; the vignette gives corner 72 against centre 120; the tone map gives 100, 191, 217 for 100, 200, 255; exposure after 0.3 s
of a dark scene has covered 15 percent of its way, after 6 s 97 percent, reaching 2.39 and coming back to 0.86 within 3 s of a bright scene; motion blur at 60 m/s cuts the
contrast of the edge to 6 percent and leaves the centre; the sun reads 0.95 visible looking at it and 0 looking away.

### 7 Details on the car

`fx_wheel_visual(fi, wheel, out)` gives the angle to draw, a blur from 0 to 1 and the squash of the tyre. The blur is a smoothstep of
the spin per frame over the spoke angle (5 spokes). Above half a spoke per frame the angle takes the stroboscopic alias. The squash is
`0.012 + 0.05 (load - 4200) / 24000`, at most 0.05. A disc above 350 C glows from dull red to yellow at 900 C (`fx_disc_glow`), drawn as a
disc behind the spokes. Dirt grows on gravel, dirt and sand with `dusty speed / 55 s`, and washes in rain at `rain (0.01 + 0.03 speed term)` per second. `fx_dirt_weight(y)` gives
the share of dirt on a panel at height y above the sill, 1 at the sill and 0 at 0.8 m, which the car renderer mixes over its panel colours with
`fx_car_dirt_tint`. `fx_draw_car` adds plates (yellow behind, white in front), lamp quads, disc glow, dirt strips on the sills and an
optional dark driver. The vehicle model already gives the body roll, pitch and suspension travel to the renderer through the pose, and the effects use the same
pose for the shadow, the lamps and the camera.

Measured by `fx_test_car`: dirt after 60 s of gravel at 20 m/s 1.000, after 60 s of rain 0.000; weight 0.73 at the sill and 0.04 at 0.7 m; wheel blur 0.00 at
0.06 rad per frame and 0.64 at 1.06 rad; squash 0.012 and 0.032; disc glow 0 at 300 C and 0.82 at 800 C.

## Parameters for audio

`fx_audio(k)` after `fx_frame_begin`:

| k | Name | Meaning |
|---|---|---|
| 0 | `rain` | rain intensity 0 to 1 |
| 1 | `wind` | ambient wind speed, m/s |
| 2 | `gust` | gust share 0 to 1 |
| 3 | `airflow` | speed of the air past the car, m/s |
| 4 | `wetness` | road wetness 0 to 1 |
| 5 | `skid` | strongest tyre slip intensity 0 to 1 |
| 6 | `loose` | 1 on gravel, dirt, sand or grass |
| 7 | `scrape` | 1 while the body touches a barrier |
| 8 | `wipers` | 1 while a wiper moves |
| 9 | `puddle` | standing water under the car 0 to 1 |

## Tests

`tools/run_fx_tests.sh` runs the eight programs of `tests/fx`. Each prints a PASS line and the numbers above.

| Test | What it checks |
|---|---|
| `fx_test_shadow` | pole shadow length at five elevations, peter-panning, acne, a control, the light by the clock |
| `fx_test_shadowpix` | the shadow in the picture against a ray test, a control with the pass off, the car shadow |
| `fx_test_light` | headlights at night, falling gain, none by day, brake light on the road |
| `fx_test_particles` | pool bounds, conservation, determinism, wind, emission against slip power, cost at the cap |
| `fx_test_weather` | puddles, grip, wet reflection, rain, snow, snow cover |
| `fx_test_post` | each stage of the post pass and the exposure time constant |
| `fx_test_cockpit` | wheel turning, mirror flip, toggle, cost cap, cameras, field of view, shake |
| `fx_test_car` | dirt, wheels, disc glow, lights list, key map, audio parameters, street lamps, brake light pixels |

## Cost

Milliseconds per frame, wall clock, mean of 24 frames after 8 warm-up frames, 14 render threads (`tools/run_fx_tests.sh bench`). Each row switches on one effect on top of the bare world frame. "Night rain" is the rain preset at 23:00 with lamps on. The machine was loaded (load average 13 to 28), so the world-only row moves by a few ms between runs.

1440 x 900

| Configuration | Day | Night rain |
|---|---|---|
| world only (effects off) | 8.48 | 5.39 |
| shadows (maps, ring, scene pass) | 10.02 | 11.30 |
| particles (2600) and precipitation | 5.57 | 5.74 |
| lights, wet roads, haze (night rain) | 5.63 | 12.80 |
| post: exposure bloom glare blur grade | 9.81 | 8.96 |
| cockpit interior | 5.65 | 7.07 |
| cockpit interior and 3 mirrors | 6.56 | 7.07 |
| car details (lamps, plates, discs) | 5.75 | 5.05 |
| all but the cockpit | 15.94 | 23.44 |
| all, cockpit view | 16.67 | 23.22 |
| all, hood view with wipers | 14.12 | 20.88 |

2880 x 1800

| Configuration | Day | Night rain |
|---|---|---|
| world only (effects off) | 15.73 | 16.39 |
| shadows (maps, ring, scene pass) | 29.73 | 29.35 |
| particles (2600) and precipitation | 18.31 | 27.51 |
| lights, wet roads, haze (night rain) | 18.02 | 41.34 |
| post: exposure bloom glare blur grade | 38.07 | 33.56 |
| cockpit interior | 20.97 | 20.76 |
| cockpit interior and 3 mirrors | 28.83 | 29.93 |
| car details (lamps, plates, discs) | 24.45 | 18.72 |
| all but the cockpit | 51.63 | 75.84 |
| all, cockpit view | 46.39 | 65.50 |
| all, hood view with wipers | 41.49 | 58.21 |

Against the world-only row, all effects but the cockpit add about 7.5 ms (day) and 18 ms (night rain) at 1440 x 900, and about 36 and 59 ms at 2880 x 1800. The 60 Hz budget of 16.7 ms holds at 1440 x 900 by day only. At 2880 x 1800 the world frame alone takes 16 ms on this loaded machine, so the adaptive resolution of the world renderer has to carry the effects, and the toggles let a user drop the dearest ones. The dearest single effects at 2880 x 1800 are the post pass (about 22 ms, mostly the 4 x 4 bright pass, the blurs and the composite, which was not tuned), the shadow pass (14 ms) and the haze and wet pass at night in rain (25 ms). The cockpit interior costs 5 ms at 2880 x 1800 and the three mirrors 8 ms more. The pass costs vary by several ms between runs here, so none of these figures is precise.


### The scene pass alone

`tests/fx/fx_bench_scene.flow` times `fx_scene_prepare` and `fx_scene_run` in seven states the drive app
visits, with particles, post and car details off. It prints a hash of the colour buffer per state and
writes the buffers with `FLOW_SCENE_DUMP=<dir>`, so a change to the pass can be checked pixel by pixel.

```
tools/run_fx_tests.sh scene
FLOW_BENCH_WORKERS=1 FLOW_BENCH_ROW=2 FLOW_BENCH_FRAMES=400 flow run tests/fx/fx_bench_scene.flow
```

The pass works a row at a time. `fxc_sceneRow` fills plain arrays of one image row (depth, position,
normal, shadow, light sums, colour, fog, albedo) in loops with no branches, and the C compiler turns
those loops into four pixels per step. Three things keep work off pixels that cannot change:

1. Caster tiles. `fxs_tri` marks the 4 x 4 texel tile of every shadow map texel it writes. A receiver
   whose tile and its eight neighbours are empty is lit, and it gets no normal and no lookup. The same
   marks let `fx_shadow_begin` clear only the tiles the last frame wrote.
2. A clear day. With no moon, light, wet ground or snow on a row, only the pixels under a caster tile
   get a normal, a lookup and, in shadow, less sun.
3. Wet streaks. The diffuse term of every light runs in the row loops. The reflection streak of a light
   on wet ground is added afterwards, on wet pixels, after a test on squares that needs no square root.

Scene pass, ms per frame, 1210 x 694 (the internal size of the app at its 1200 pixel floor), fastest
of 40 frames, Apple M4 Max. The machine was loaded during every run (load average 16 to 100).

| State | 12 threads before | 12 threads now | 1 thread before | 1 thread now |
|---|---|---|---|---|
| day, car shadows 24 m (app default) | 2.02 | 0.47 | 17.8 | 3.1 |
| day, shadows 110 m and terrain ring | 2.41 | 0.96 | 23.6 | 6.1 |
| night clear, lights and moon | 2.68 | 1.52 | 25.5 | 9.4 |
| night rain, wet and reflections | 3.33 | 3.02 | 31.0 | 15.9 |
| night rain, wet off (app tier 1 and up) | 2.73 | 1.60 | 25.9 | 9.7 |
| night fog, haze cones | 2.70 | 1.78 | 26.0 | 9.7 |
| day snow | 2.00 | 0.55 | 18.2 | 2.9 |

Single-threaded, the colour buffers of the day, night clear and night rain states are identical to
the old pass bit for bit. The night fog state differs in 4 of 839,740 pixels by one level, from the
single precision light arithmetic. The wet state sits at 3 ms on 12 threads because its cost is the
reflection march and the wet tile map (`wrNearest` and five terrain samples per tile), which this
work did not restructure.

### The scene pass on the GPU

With the Metal backend the scene pass runs as a compute kernel inside the command buffer of the raster
pass, on the colour and depth textures, before the image is read back. The kernel is
`libraries/game-engine/native/metal/scene.metal`. It follows `fxc_sceneRow` term for term: normals from
depth, the two shadow maps with four taps, the moon, point and spot lights, snow cover. The shadow maps
are page aligned, so Metal reads them in place and nothing is copied.

`fx_frame_end` asks for it with `fx_scene_gpu_request` before `rr_render`. Three cases stay on the CPU:

- Wet ground. The wet tile map is built from the depth buffer, which the CPU has only after the readback.
- The terrain shadow ring.
- Pixels the CPU draws after the raster: water and the car. `fx_scene_run` finds them by comparing the
  depth buffer with the depth that came back from the GPU, and runs the CPU pass on those columns alone.

Blended overlays (skid marks, lamp quads) are drawn after the GPU pass and blend over the lit image.
Before, the pass ran over them.

`FLOW_DRIVE_SCENE_GPU=off` or `fx_set_scene_gpu_enabled(false)` selects the CPU pass. `fx_scene_gpu_used`
reports what the last frame did.

Checked with `tests/fx/fx_bench_scene.flow` at 1210 x 694 by dumping both images (`FLOW_BENCH_SCENE_GPU=0`
for the CPU, `FLOW_BENCH_BLOCK=1` for a block drawn on the CPU after the raster, as the car is):

| State | Pixels that differ from the CPU pass | By more than 2 levels | Largest |
|---|---|---|---|
| day, car shadows | 0.02 percent | 11 | 7 |
| night clear, lights and moon | 0.87 percent | 93 | 9 |
| night rain, wet off | 0.13 percent | 117 | 9 |
| night fog | 0.58 percent | 122 | 9 |
| day snow | 0.02 percent | 0 | 1 |

Inside the CPU-drawn block the two images are identical. The differences above 2 levels sit on the
one pixel outline of the block and on depth edges, where the GPU reads the neighbours the raster
drew. The rest is single precision rounding.

CPU time of the scene pass with the block in the picture, one thread, fastest frame: day 2.5 ms on the
CPU pass and 0.8 ms after a GPU pass, night with head lamps 9.4 ms and 0.9 ms. At 3024 x 1732 on 12
threads the night figure was 17.9 ms and 1.1 ms on a loaded machine, with about 1.5 ms more in the
raster stage for the kernel.

### The post pass on the GPU

With the Metal backend the end of the frame is one GPU step: the bloom chain, the post composite with the
flare ghosts, the antialias and sharpen of the resolve, and the scale to the window. The kernels are in
`libraries/game-engine/native/metal/post.metal` and follow `fxo_downWorker`, `fxo_glow`, the blurs,
`fxo_mergeWorker`, `fxo_compositeWorker`, `fxo_ghosts` and `rr_fxaa_rows` term for term, quantising to bytes where the CPU code does. The colour buffer is page
aligned and the GPU reads it in place.

`fx_frame_end` marks its `fx_post_run` with `fx_post_gpu_frame`, and the composite is then handed to
`rr_resolve` with `rr_metal_post_request`. A caller that runs `fx_post_run` itself and reads the colour
buffer, as the tests do, gets the CPU composite. After a GPU frame the colour buffer holds the image from
before the post pass, and the finished image is `rr_out_ptr`, which waits for the GPU.

The exposure measurement stays on the CPU. It reads a sparse sample of the image.

`FLOW_DRIVE_POST_GPU=off` or `fx_post_set_gpu_enabled(false)` selects the CPU composite.
`fx_post_gpu_used` reports what the last frame did.

`tests/fx/fx_test_postgpu.flow` finishes one image both ways and compares the resolved bytes in five
cases that between them use bloom, the sun glow, lens dirt, ghosts, motion blur, both grades, grain, both
tone paths, the vignette, antialias and two scale factors. A byte may differ by one level. In the last run
4 to 32 bytes did, of 768,000 or more, and none by more than one. The seven bench states agree the same way,
except one pixel of the night state that is 4 levels off.

At 3024 x 1732 with antialias on, the CPU path spent 1.6 ms on the bloom chain, 3.9 ms on the composite
and 1.7 ms on the resolve. On the GPU those three are a 0.7 ms wait.

## Commands

```
tools/run_fx_tests.sh                       all tests (about 2 minutes)
tools/run_fx_tests.sh bench                 the cost table (several minutes)
FLOW_GFX_RECORD_SCALE=2 flow record examples/fx/fx_showcase.flow --frames 660 --skip 3 --out scratch/fx_frames
FX_OFF=1 FLOW_GFX_RECORD_SCALE=2 flow record examples/fx/fx_showcase.flow --frames 660 --skip 3 --out scratch/fx_off
FX_SEG=3 FLOW_GFX_RECORD_SCALE=2 flow record examples/fx/fx_showcase.flow --frames 120 --skip 3 --out scratch/fx_frames
```

`--skip 3` keeps every third frame, 10 pictures per second of the 30 Hz run. The frames are raw PPM at 1440 x 900 and 3.9 MB each,
so 220 frames take 860 MB. Delete the folder after use. The GIFs and stills in `docs/media/fx` were cut from such a run.

| Still | Scene |
|---|---|
| `fx_launch.png` | launch in daylight, car and tree shadows |
| `fx_gravel_slide.png` | handbrake slide on gravel |
| `fx_rain_chase.png`, `fx_rain_hood.png` | rain on the road, wipers in the hood view |
| `fx_night_town.png`, `fx_night_cockpit.png` | night in a town, the cockpit |
| `fx_barrier_scrape.png` | barrier scrape |
| `fx_cockpit_sun.png` | cockpit at low sun |

## Limits

- Nothing was run in a window. Every picture is from the headless recorder at scale 2.
- Object shadows come from objects within 135 m, as boxes and cones. Leaves do not cast dappled light and trunks are left out. Terrain
  shadows use cells of 8 m, so a small ridge shadows softly.
- The wet pass finds roads from tiles, so the edge of a puddle is as coarse as a tile and only road pixels with a grey colour are wet.
  Reflections of objects show only inside puddles and only for what is on the screen.
- Lamp and window light has no shadows. Windows are emissive triangles and a light that reaches them adds to them.
- The cockpit is a flat overlay. It has no depth, no hands and no reflection of the dashboard in the screen. The HUD dial is the
  caller's.
- Mirrors have no fog or effects of their own and show no car body.
- Lightning is not implemented. Brake dust and flames are small.
- The particle sprites are camera facing discs. The tyre smoke does not curl.
- The machine had a load average of 15 to 70 during every measurement, so times are higher and noisier than an idle machine gives.

## Compiler problems

Found with `flow` 2.0.0 while building this. Each reproducer was run here.

1. A private function name that two modules define is renamed with `#define name __flowc_m<i>_name`, and the writer handles two
   digits of `i`. At a module index of 100 or more the first character is `48 + i / 10`, which is `:` for 100 to 109 and `;` for
   110 to 119, and clang stops with `expected ';' after top level declarator`. The limit of modules is 128. Reproducer:

   ```
   mkdir t && cd t
   i=0; while [ $i -lt 104 ]; do printf 'export function f%d() -> i32 {\n    return %d\n}\n' $i $i > m$i.flow; i=$((i+1)); done
   for n in da db; do printf 'function helper(x: i32) -> i32 {\n    return x + 1\n}\nexport function %s_run() -> i32 {\n    return helper(1)\n}\n' $n > $n.flow; done
   { i=0; while [ $i -lt 104 ]; do echo "import .m$i { f$i }"; i=$((i+1)); done
     echo 'import .da { da_run }'; echo 'import .db { db_run }'
     echo 'function main() -> i32 {'; echo '    let mut s: i32 = da_run() + db_run()'
     i=0; while [ $i -lt 104 ]; do echo "    s = s + f$i()"; i=$((i+1)); done
     echo '    println(s)'; echo '    return 0'; echo '}'; } > main.flow
   flow run main.flow     # in a directory under a flow.toml
   ```

   In this repository `drive.drv_gearbox` and `vehicle.driveinput` both define a private `approach`. With the HUD modules added to the
   drive example the gearbox reached index 100 and the build failed. The showcase draws a small text HUD to stay under that index.
2. `for i in 5 to 3` runs twice, with i = 5 and 4. A range whose end is below its start counts down. A loop over a clipped box
   that can be empty needs an explicit test. The picture of the first cockpit was 100 times slower and full of stripes until the
   loops were guarded.

   ```
   function main() -> i32 {
       let mut n: i32 = 0
       for i in 5 to 3 { n = n + 1 }
       println(n)
       return 0
   }
   ```

   prints 2.
3. `elif` inside an `if` that is used as an expression gives `'elif' is a reserved word and cannot be used as a name`. The statement
   form works. `let x: f64 = if a { 1.0 } elif b { 2.0 } else { 3.0 }` fails, and `else { if b { 2.0 } else { 3.0 } }` passes.
4. `let c = make()` where `make` returns `ptr<S>` loses the pointer type in `println(c.field)`: the C reads `(c).field` and clang asks for
   `->`. `let c: ptr<S> = make()` works.
5. `//` as a comment gives `unexpected token '/'` at the second slash. The comment sign is `#`.
