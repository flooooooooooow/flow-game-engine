# Terrain, trees, sky, water and roads

This document describes the world rebuild that followed the first live run of the driving example. That run showed trees that looked bad, mountains that looked bad, objects on the road, no frame counter, no proper sky, no day and night cycle and flat ground textures. Each point is dealt with below, with the algorithm, the parameters, the cost, the interface that the integrated example must call, and the limits.

Everything is procedural and written in Flow. No asset file was added, so there is nothing to record in `THIRD_PARTY_NOTICES.md`.

Machine: Apple M4 Max, 14 cores, macOS 25.2, Flow 2.0.0. The machine was shared with other jobs during every measurement, with a load average between 9 and 25, so timings carry a spread of 10 to 30 percent.

## 1. What was added

| Area | Where | Size |
|---|---|---|
| Height function: ranges, hills, plateaus, rivers, lakes | `libraries/game-engine/src/world/base.flow`, `libraries/game-engine/src/world/noise.flow` | rewritten |
| Road signed distance, one road query for everything | `libraries/game-engine/src/world/road.flow` | `wrSdf`, `wrNodeCurv`, `wrNearest` rebuilt |
| Objects: species, placement, furniture, towns, parallel tile fill | `libraries/game-engine/src/world/objects.flow`, `libraries/game-engine/src/world/scatter.flow` | rewritten |
| Meshes and noise tables | `libraries/game-engine/src/nature/assets.flow` | new module |
| Sky, sun, moon, clouds, stars, light | `libraries/game-engine/src/sky/sky.flow` | new module |
| Frame counter and performance overlay | `libraries/ui/src/hud/world_perf.flow` | new module |
| Road ribbon, markings, kerbs, lamp pools, seasons | `libraries/game-engine/src/world/scene.flow` | extended |
| Ground colour, curvature occlusion, rivers | `libraries/game-engine/src/world/chunk.flow`, `libraries/game-engine/src/world/surface.flow` | extended |
| Rasteriser: parameters, ground detail, water, sky, wind, level of detail | `libraries/game-engine/src/render/raster.flow` | extended, additive |

The module count is the limit that matters, because a Flow program may import at most 128. This work adds three modules (`nature.assets`, `sky.sky`, `hud.world_perf`) and removes one (`world.templates`), so the net change is two. `apps/drive/world_demo_replay.flow` and `examples/world/nature_stills.flow` compile with the new modules.

## 2. Interface for the integration

The integrated example is owned by the `drive-full` branch. These are the calls it makes. `apps/drive/world_demo.flow` already makes them through `drive.appview`, which is the reference.

### Per frame

```
wscSetFrameDt(dt: f64)                      seconds of the frame, paced time is fine
wscBegin(camx, camy, camz, dx, dy, dz, fovDeg, hours, maxChunks, maxTiles) -> i32
                                            pass hours = -1.0 to let the sky clock run
wscFinish(ow, oh) -> i32
wpfPush(frameMs)                            after the present, with the total frame time
wpfStage(stage, ms)                         0 sim, 1 stream and scene, 2 raster, 3 post, 4 present
wpfSetScene(iw, ih, ow, oh, drawKm, tris, instances, chunksResident, chunkSlots, chunksDrawn, quality)
wpfDraw(g: Gfx, x, y, k: f64) -> i32        draws the overlay, returns its height in pixels
```

`maxTiles` of 24 is right now, because tiles are filled on the worker threads. Before the first frame call `wscInit()`, which builds the road network, the sky tables, the meshes and the pools. It calls `woInit(1000)`, so 1000 object tiles of 128 m are resident at most.

### Clock and sky (`sky.sky`)

```
skySetClock(hours)  skyScrub(dh)  skySetDay(dayOfYear)  skySetLatitude(deg)
skySetSpeed(hoursPerSecond)  skySetPaused(bool)  skyHours()  skyDay()
skySunElevation()   skyMoonElevation()   skyMoonPhase()     sine of elevation, lit fraction 0 to 1
skySunDir(out: ptr<f64>)  skyMoonDir(out)     unit vectors, x west, y up, z north
skySunLight(out)  skyAmbient(out)  skyFogColor(out)  skyLightDir(out)
skyNight() -> f64      0 by day, 1 at night
skyLampLevel() -> f64  0 to 1, the rule for lamps, windows and headlights
```

`wscBegin` calls `skyUpdate` itself. A caller that draws without the scene module calls

```
skyUpdate(dt, cover, storm, fogK, wind, windDir, camx, camy, camz, fwdX, fwdZ)
```

once a frame. Its output goes to the renderer as parameters and tables (`rr_set_param`, `rr_set_table`), see section 5.

### The sky as a function of a direction, for reflections

```
skyColor(dx: f64, dy: f64, dz: f64, out: ptr<f64>) -> void
```

The direction is a unit vector with y up and x toward the west. `out` receives red, green and blue in display units (0 to 1 for the sky, a little above 1 close to the sun). It is the clear sky from the current time, plus the moon's sky glow and the bloom around the sun. It does not include clouds, the sun disc or stars. It returns the horizon colour for a direction below the horizon. It reads two table entries, an `acos` and a few square roots and takes 33 to 70 ns a call (`tests/nature/nature_test_sky.flow`). The car shader calls it with the mirror direction. A caller that wants clouds in the reflection multiplies by `1 - 0.5 skyCloudCover()`.

### The road distance function

```
wrSdf(x: f64, z: f64) -> f64      metres to the edge of the nearest carriageway, negative on the road
wrNearest(x, z, maxd, out) -> bool   out[0] signed distance to the centre line, out[5] its size, out[4] kind, ...
wrNodeCurv(i) -> f64              curvature in 1/m, positive toward the driver's right
```

`wrSdf` is `wrNearest` distance minus the half width of that road. The height function, the surface classifier (`wsClassify`), the object placement and the collision queries all read it, so the pictured road, the surface under the tires and the objects agree. `wrNearest` now returns the true distance with a sign. It used to return the offset along the normal of the nearest segment, which is shorter than the distance beyond the end of a road.

### Objects

```
woFrame(camx, camy, camz, fullR, billR, maxGen)    called by wscBegin
woSetQuality(density, lodBias)                      the cheap quality scaler, see section 9
woQuery(x, z, r, out, cap, maxGen) -> i32           collision kinds 0 conifer, 1 broadleaf, 2 rock, 3 post, 4 building
woQueryAll(x, z, r, out, cap, maxGen) -> i32        template kinds (nature.assets NK_*) with the ground cover
woNear(kind, x, z, r, out, cap) -> i32              resident instances of one kind as (x, z, yaw)
```

`woQuery` keeps its meaning. Shrubs, ground cover and small stones are not returned. Guard rails, signs, chevrons, lamps and mile markers are returned as kind 3.

### Keys of the world example

| Key | Action |
|---|---|
| F | fps and performance overlay |
| G | clock speed: 1, 60, 600 or 3600 game seconds per second (default 60) |
| P | pause or resume the clock |
| [ and ] | scrub the time, held |
| K | season: spring, summer, autumn, winter |
| T | weather |

### Lamps and headlights

The rule is `skyLampLevel()`. The lamps switch on as the sun passes 3 degrees above the horizon and are fully lit at 3 degrees below it. The windows of the houses follow it and about two thirds of them are lit. A headlight in the car module uses the same value.

## 3. Roads are clear

### The complaint, reproduced

`tests/nature/nature_baseline_clear_roads.flow` at the first commit of this branch filled every tile within one tile of a road with the old generator and compared each object's footprint with the road. The result on the 914 tiles:

| Measure | Old generator |
|---|---|
| Objects examined | 81,007 |
| Footprint reaching the carriageway, using the true distance | 0 |
| Rocks within a 3 m verge | 20 |
| Objects wrongly shown as inside, when the offset along the segment normal was used | 8 |

The old placement tested the offset along the normal of the nearest segment. Past the end of a road that offset is small while the point is 25 to 40 m away, so it rejected too much there, and its margin for rocks (4 m) was smaller than a large rock (3.1 m across) plus a verge. The trees stood 7.5 m from the edge, which is under the radius of a large broadleaf canopy plus its shadow. Seen from a car those canopies overhang the road, and a far tree drawn as a billboard of 7 m width reaches it. Road ends and coarse terrain also drew the road narrower than it is.

### The fix

Placement reads `wrSdf` and the real radius of the object (the width of its template times its scale). The distance from the edge of the carriageway must be at least

| Object | Clearance |
|---|---|
| Tree | max(3.5 + 0.35 r, r + 2.0), r the canopy radius |
| Rock | r + 2.5 |
| Shrub | r + 1.2 |
| House | r + 7 |
| Ground cover | 0.6 m (up to the kerb) |

The road ribbon (section 8) draws the road at its true width at every distance, so a billboard tree is not seen on a road that the coarse terrain has blurred.

### Furniture by rule

| Furniture | Rule | Offset from the edge |
|---|---|---|
| Delineator posts | every 48 m, both sides | 0.9 m |
| Speed signs | every 800 m on paved roads, both sides, 30, 50 or 80 from the curvature of the next 140 m | 2.0 m |
| Curve chevrons | every 24 m where the curvature exceeds 1/154 m, on the outside of the bend, arrow toward the turn | 1.6 m |
| Mile markers | every kilometre | 2.0 m |
| Lamp posts | every 30 m within 230 m of a town centre, every 60 m on the other side | 2.4 m |
| Guard rails | on sections where the ground 8 m outside the edge is more than 2.4 m below the road | 1.0 m |

A piece of furniture is skipped if it would stand inside the carriageway of another road, which happens where roads meet.

### The test

`tests/nature/nature_clear_roads.flow` fills the same 914 tiles and the four towns. Result:

| Measure | New generator |
|---|---|
| Obstacles examined (trees, rocks) | 72,148 |
| Reaching the carriageway | 0 |
| Within 2 m of the edge | 0 |
| Trunks closer than 3.5 m | 0 |
| Smallest clearance (m) | 2.0005 |
| Furniture examined | 2,176 |
| Furniture offset from the edge, smallest and largest (m) | 0.89 and 2.40 |
| Buildings, smallest clearance (m) | 184 buildings, 7.74 |
| Surface and signed distance disagreements | 0 of 3,220 |

The test also counts the pieces: 1,407 posts, 53 speed signs, 30 chevrons, 62 lamps, 22 mile markers and 602 rail sections.

## 4. Mountains

### The height function

`wbHeightEx(x, z, out, lakes)` in `world.base` is the one height function. `wtHeight` adds the four town discs and the road cut and fill on top of it. The renderer, the physics window, the objects and the roads read `wtHeight`. It is evaluated point by point, in any order, from any thread, and needs no stored data.

| Part | Method |
|---|---|
| Domain warp | two fractal fields of three octaves bend the coordinates by up to 240 m |
| Lowland and foothills | derivative-damped fractal: each octave is divided by 1 + \|sum of the gradients so far\|^2, so steep ground stays smooth and gentle ground keeps its bumps. This imitates the smooth flanks and sediment fans of hydraulic erosion. Inigo Quilez, "Elevated" and "Advanced value noise", https://iquilezles.org/articles/morenoise/ |
| Ranges | ridged multifractal of seven octaves: each octave is (1 - \|n\|)^2, weighted by the previous octave so crests are sharp and the valleys between them smooth, with the same derivative damping. F. Kenton Musgrave, "Procedural Fractal Terrains", in Ebert et al., Texturing and Modeling, 3rd edition, 2003. Features start at 2.4 km. A slow mask chooses where ranges stand. Peaks reach 1,440 m |
| Plateaus | benches of 90 m with flat treads and steep risers between 110 m and 900 m, off the ranges |
| Rivers | the valley is carved along the zero set of a warped noise of period 2 km, 8 m deep in the lowland. The water surface follows a smoothed copy of the ground. This is an analytic stand-in for flow accumulation: there is no drainage grid, so a river never joins another and does not always run downhill |
| Lakes | a list built on first use, on a grid of 2.6 km cells, kept where the ground is under 190 m and the centre is over 3.9 km from the start. The bed is 9 m under the water level, the banks about 10 degrees, and the ground is pulled toward the bowl on a skirt of 600 m. Four lakes of 157 to 366 m radius result |
| Crags and detail | rough rock on the ranges, 2 m ground noise elsewhere |
| Start area | flat to 1.4 km (15.6 to 16.5 m), relief grows to full strength at 4.6 km |

Erosion is a damped fractal and the river valleys. There is no grid erosion pass and no thermal erosion in the height. Thermal erosion shows only in the surface: scree on gentle rock slopes and darker faces on cliffs (`wcColour`).

The normal and slope come from the chunk grid. The curvature across one cell (the discrete Laplacian divided by the cell size) becomes a baked occlusion: 1 on open ground, down to 0.5 in a hollow, up to 1.08 on a crest. It multiplies the ground albedo in `wcFill`.

### Roads still follow the ground

The road builder reads `wbHeight`, so roads find valleys and passes. The first 2.6 km on each side of the origin is straight and has a grade under 6 percent, which `tests/world/test_road.flow` still checks.

### Cost

One thread, 200 chunks of each level (`tests/nature/nature_bench_chunk.flow`, before on the commit before this branch):

| | Before | After |
|---|---|---|
| Chunk, mountains, level 0 to 3 (ms) | 0.33, 0.34, 0.37, 0.39 | 0.52, 0.55, 0.58, 0.58 |
| Chunk, lowland, level 0 to 3 (ms) | 0.32, 0.33, 0.35, 0.42 | 0.46, 0.50, 0.55, 0.63 |
| Height query (ns) | 200 | 322 |

The live loop generates up to 24 chunks a frame on 14 threads, so a frame spends 0.9 ms on it where it spent 0.6 ms. `tests/nature/nature_test_terrain.flow` bounds a chunk at 1.2 ms. The seam test (`tests/world/test_seams.flow`, 1,299 shared edges) and the height agreement test (32,670 vertices against `wtHeight`) pass unchanged.

### What the images show

`docs/media/nature_mountains_far.jpg`, `nature_mountains_mid.jpg`, `nature_mountains_near.jpg` and `nature_peak_snow.jpg` show a range from 8.7 km, 4.7 km and 1.8 km. The silhouettes have sharp crests and separate peaks, the flanks are eroded into gullies and the haze thickens with distance.

Critique. The peaks are isolated massifs more than continuous ranges, and the ridged noise gives the same pointed spire shape too often. Strata read as marble swirls on the steepest slopes because a vertex colour carries them at the chunk resolution. Snow collects on the gentle upper slopes and in hollows and is thin on the faces, which is right, but the snow line has no wind or aspect effect.

## 5. Ground texture and aerial perspective

### Per vertex

`wcColour` blends the material by altitude, slope, curvature, moisture and forest:

| Surface | Model |
|---|---|
| Grass | lush green in the damp lowland, olive and straw with altitude and on the dry side of the moisture noise, broad patches of different tone, a dark floor of needles under forest |
| Rock | strata that follow the altitude between grey, ochre and a cool dark with a slow wobble, lighter scree on gentle slopes, darker cliffs, tinted by a broad noise |
| Dirt | warm brown, and dark wet mud close to the water |
| Sand | the first 1.4 m above the water |
| Snow | from the live weather and the snow line, with a slope term: snow lies on faces up to about 70 degrees |
| Water | turquoise in the shallows, deep blue below 5 m, foam on the first 35 cm |
| Asphalt | grey with low-frequency tone variation |

### Per pixel

Terrain and ribbon triangles carry a class (1 grass, 2 sand, 3 dirt, 4 gravel, 5 rock, 6 snow, 7 asphalt, 8 water) in the top byte of the vertex colour. The rasteriser stores the class of each pixel it writes and runs one detail pass over each band after the triangles (`rr_detail_pass`). The pass reads the depth, rebuilds the world position and multiplies the colour by a class function of three table scales (texels about 0.9 cm and 2 cm, 33 cm, and 2.9 m). The table is 1024 x 1024 words with four channels built in `nature.assets`: smooth fractal noise, white noise, the distance to the edge of a cellular pattern (cracks) and ridged noise. Nothing is read from a file.

| Class | Detail |
|---|---|
| Grass | blades and clumps, patches of dry grass, a drift from green to straw |
| Rock | strata from the world height in three frequencies, so a cliff shows layers whichever way it faces, cracks from the cell edges, grain |
| Snow | ripples across the wind, a faint blue in the troughs, sparkle |
| Asphalt | aggregate speckle, hairline cracks, patches |
| Gravel and dirt | pebbles and clods |
| Sand | ripples and grain |

Each scale fades out when its texel is smaller than a pixel, so far ground has no shimmer and no cost. The detail ends at 280 m. The macro colour variation that removes tiling is the vertex colour, which carries noise of 220 m and 30 m wavelength, and the three table scales have periods of 4 m, 85 m and 750 m, which do not repeat together.

The detail is the most expensive new item: about 12 ms of the 2880 x 1800 frame on the road views (section 9). `wscSetQuality(detail, skyGrid)` sets it: 0 off, 1 without the finest scale, 2 full.

### Aerial perspective

The fog follows 1 - exp(-k d) as before, with the horizon colour taken from the sky tables in the camera's heading. The extinction now differs by channel: the exponents are 0.88, 1.0 and 1.18 for red, green and blue, which is a weak form of the wavelength dependence of Rayleigh extinction. Distant ground loses its blue and green first and takes the colour of the horizon. Under cloud the fog colour moves toward grey (`skyUpdate`). `rr_set_haze` still takes the last 38 percent of the draw distance to full fog.

## 6. Trees and vegetation

### Geometry

The trees are grown by `nature.eztree`, a port to Flow of the skeleton generator of EZ-Tree (Daniel Greenheck, [eztree.dev](https://www.eztree.dev/), MIT). A tree is a queue of branches. A branch is a run of sections: each steps along the branch, turns by a random gnarliness that grows as the branch thins, twists about its axis and bends toward a force direction. Child branches leave the parent at an angle, in shuffled slots round it, no lower than a set fraction of its length. The last level carries the leaves, placed the same way, and a deciduous branch also continues from its tip. The module follows `#growBranch`, `generateChildBranches`, `generateLeaves` and `#recordLeaf` of `src/lib/tree.js`, with the random numbers of `src/lib/rng.js`, and the species are the numbers of `src/lib/presets`.

Two things differ from EZ-Tree. The child and leaf counts are lower, because a template has 1,600 triangles and the presets describe trees of many thousands. And a leaf is a kite of two triangles in one colour where EZ-Tree draws a textured card, because the rasteriser has vertex colours and no alpha. A leaf is darker toward the middle of the crown, and its normal leans away from the middle, so the crown is lit as one volume. The leaves are drawn larger to make up for their number.

`nature.assets` turns a skeleton into a mesh: the branches as tubes down to a level that depends on the species, then the leaves.

![The seven species at 20, 60, 130 and 260 m, each row at the same size on the page](media/nature_tree_sheet.jpg)

| Species | EZ-Tree preset | Children per level, leaves per twig | Height | Triangles (every leaf / at the least) |
|---|---|---|---|---|
| Oak | `oak_medium` | 5, 3, 2 and 6 | 12.1 m | 1356 / 162 |
| Birch | `aspen_medium`, white bark | 9, 3 and 9 | 12.8 m | 1340 / 142 |
| Poplar | `aspen_medium`, branch angles times 0.27, branches from 16 percent of the trunk | 14, 2 and 7 | 19.1 m | 1410 / 134 |
| Pine | `pine_medium` | 30 and 16 | 14.6 m | 1370 / 148 |
| Spruce | `pine_large` | 36 and 14 | 17.7 m | 1490 / 152 |
| Dead tree | `oak_medium`, no leaves, twigs drawn | 5, 3, 2 | 8.5 m | 760 / 330 |
| Shrub | `bush_1` | 6, 3, 2 and 4 | 2.5 m | 1236 / 146 |

`examples/world/tree_sheet.flow` draws the picture above and prints the counts.

Ground cover: a grass tuft of 14 blades (14 triangles), a fern of 8 arching fronds (16), flowers with yellow, white and violet heads (stems and 7 small blobs). Rocks are flat-shaded faceted ellipsoids with per-vertex radius noise and moss on the upward faces: a boulder of 80 faces, a slab of 20 and a group of five stones. The exact counts are printed by `tests/nature/nature_test_assets.flow`, which also checks heights, widths and the budget of 1,600 triangles.

### Levels of detail

1. One mesh for every distance, to the end of the mesh range of 150 m. Every leaf is drawn to 26 m. Past that the share of the leaves drawn falls as the distance to the power 1.35, down to a tenth, and each leaf that is left grows about its foot by one over the square root of the share, so the crown keeps its area and its outline. The leaves are stored in an order whose every prefix is spread over the crown, and the last leaf drawn grows from nothing, so the count changes without a step. The twigs are dropped at 36 m and the first level of branches at 60 m, and a dark core is drawn once fewer than six leaves in ten are left, so a far crown is not see-through. There is no second model and no cross-fade between two models.
2. The impostor takes over across the end of the mesh range with the screen-door dither. From 22 pixels wide, and within 2.2 times the mesh range, it is the outline of the tree itself: a fan round the crown centre whose 16 radii were measured from the model, with every second one drawn in.
3. Smaller than that it is the plain billboard, to 1.6 km. Its two colours are the means of the lower and the upper half of the leaves of the model, measured from the model. Conifers are one triangle. Broadleaf trees and pines are a trunk and a crown polygon of eight sides, four when the tree is under 11 pixels wide and one triangle under 4 pixels.

### Placement

Forest density is `wfForest` (a noise, a glade mask, an altitude falloff to the tree line at 780 m and a slope falloff). The species depend on altitude and moisture: dead trees and spruce near the tree line, spruce, pine and birch above 430 m, a mix with oak from 230 m, oak, birch, spruce and pine below, and poplar where the moisture exceeds 0.62. Shrubs thicken at forest edges. Ferns grow in damp forest, flowers in meadows (`wfMeadow`), grass elsewhere. Rocks follow the slope and the altitude. Each tree has its own scale (0.7 to 1.35, smaller near the tree line), a tint and a yaw.

### Wind, seasons and shadows

The rasteriser moves the vertices of templates flagged for sway by the square of their height fraction times a gust. The gust is two sine waves in time and world position, scaled by the weather's wind speed. The foliage also flutters. The amplitude follows the height of the template, so grass bends by centimetres and a pine by about a metre.

`wscSetSeason(i)` and the K key set a tint for the leaves and the grass, snow on the trees in winter and a snow line offset. Spring is a fresher yellow-green, autumn is orange and winter grey with snow on the upward faces. The seasons are renderer parameters, so a change regenerates nothing.

Shadows are soft blobs under each tree within 90 m: two nested octagons. There are no cast shadows from the trees. Cloud shadows over the ground are in section 7.

## 7. Sky and time of day

### Clear sky

Single scattering by air and aerosol is integrated along the view ray and tabulated. The method is Nishita, Sirai, Tadamura and Nakamae, "Display of the Earth taking into account atmospheric scattering", SIGGRAPH 1993, as set out in Scratchapixel, "Simulating the Colors of the Sky". The coefficients are those of Bruneton and Neyret, "Precomputed atmospheric scattering", EGSR 2008: Rayleigh 5.8e-6, 13.5e-6 and 33.1e-6 per metre with a 8 km scale height, Mie 4e-6 per metre with extinction 4.4e-6, a 1.2 km scale height and asymmetry 0.76. Twelve view samples are spaced quadratically from the observer and five light samples each. The shadow of the planet is tested, so twilight and the red low sun follow from the integral. A small isotropic term stands in for the multiple scattering that single scattering leaves out.

The result is a table of 40 x 40 display colours indexed by the square root of the elevation sine and of the angle between the view's horizontal direction and the light's. The table for the sun and the table for the moon are rebuilt in slices of 110 entries a frame while the clock runs, or at once when the clock is set. A full rebuild is 1,600 entries per table. Display colours are `1 - exp(-L k)` with an exposure k of 2.6.

Measured values at 52 degrees north on the June solstice (`tests/nature/nature_test_sky.flow`): zenith at noon (0.26, 0.44, 0.68), sunlight blue over red 0.83 at noon and 0.07 at sunset.

### Sun and moon

The sun comes from the declination (day of year) and hour angle, with the standard elevation formula: 61.4 degrees at noon at 52 degrees north on day 172, as expected. The day at the equator on the equinox is 12.1 hours.

The moon has a synodic age from an arbitrary new moon and an ecliptic longitude of the sun's plus the phase angle, converted to the equatorial frame with an ecliptic latitude of up to 5.1 degrees. The phase is the geometry: the shading of the disc is the sun's direction in the moon's frame. The lit fraction runs from 0.001 to 0.998 over 30 days. The moonrise delay on the equator averages 46.5 minutes a day against the 49 minutes expected. It is not an ephemeris. The error is a few degrees.

### Clouds

A plane at 2400 m over a tileable noise table of 256 x 256 (three scales sampled), drifted by the wind and evaluated per pixel. The light on a cloud comes from a second sample taken toward the sun: thin on the sun side means lit, thick means dark, and thick interiors are darker than edges. Cover follows the weather (`wwCloud`) through a threshold on the density. The colours of a lit cloud and of its base come from the sun and the ambient light, so a cloud is orange at sunset and grey under a storm. The same layer shades the ground: for each terrain vertex the cloud density is sampled where the sun's ray crosses the layer, and the sun term is dimmed by up to 55 percent (`rr_p[RP_CLOUD_SHADOW]`). The shadows drift with the clouds.

### Stars, moon disc and sun disc

At night 0.75 percent of the cells of a three-dimensional lattice on the sphere hold a star, with a random magnitude and tint, drawn as a spot of about a pixel, rotated about the celestial pole by the sidereal angle. A band of noise stands for the galaxy. Stars fade at dawn between 17 and 5 degrees under the horizon and are dimmed by cloud and by a bright moon. The moon is a disc of 1.3 degrees with a terminator, dark patches and a bloom. The sun is a disc with a bloom and takes the colour of the transmittance.

### Light on the ground and the objects

The directional light is the sun while it is up and the moon after it, blended by their intensities. The sun colour is the transmittance of the atmosphere along its ray, dimmed by cloud. The ambient light is the sky table sampled at twelve directions, mixed toward grey under cloud, with a floor for night and a lift at dusk and dawn. The fog colour is the sky table at 2 degrees above the horizon in the camera's heading, so the haze matches the sky behind it. Rain and fog use the same weather values as before.

### Night and the lamps

At night the ambient light is blue, about 0.06 over the whole ground. The lamp rule and the windows are in section 2. Under each lamp a pool of warm light lies on the road, a fan of triangles added to the image (soup mode 2, `rr_band_shade`), 8.5 m in radius, bright at the centre and zero at the rim.

### What the images show

`docs/media/nature_forest_*.jpg`, `nature_sky_*.jpg`, `nature_town_day.jpg`, `nature_town_night.jpg`, the before and after sheet `nature_before_after.jpg` and the drive `nature_drive.gif` (2.6 MB, a drive from 5:00 to 23:00 with a storm).

Critique. The sunset sky and its clouds are the best result: the glow, the reddened clouds and the haze all follow from the model. The clear noon sky has the right blue but the clouds near the horizon are small scattered puffs, a result of the cloud table's scale at grazing angles. The night sky is dark with sparse stars, and the galaxy band is faint. The storm sky is a uniform grey sheet with little form, because one layer has no height structure. Wet roads darken but do not reflect the sky.

## 8. Roads

The road is drawn as a ribbon over the terrain: three soups (paved near the camera, unpaved near, and the far road to 3.5 km). The near ribbon is cut into 15 bands across the 8.4 m of a paved road: shoulder, edge line, lane, three bands of a polished wheel path (darkest in the middle, so no hard edge), the strip between the wheel paths, again, the centre line. Per segment there are tone variations, patches of newer or older asphalt, hairline cracks, tar snakes, and edge lines and centre dashes that have worn thin or gone. The centre line is 3.6 m of every 12 m. Wet roads darken by 38 percent. Near a junction the lines are left off. The unpaved road has two ruts. In a town the road has a kerb of 0.14 m and a pavement. The ribbon is lifted 3 cm over the ground near the camera and 5 cm plus 0.25 percent of the distance far away, so it stays above the coarse terrain.

Wheel paths: the tyre-polished lines follow the lane layout, 0.8 m either side of each lane centre and 0.6 m wide. The ribbon triangles carry the asphalt class, so the per-pixel detail gives them aggregate and cracks.

## 9. Water

Lakes and the sea draw with a per-pixel water shader: the vertex colour carries the depth (turquoise to deep blue) and foam, the shader adds a Fresnel mix with the sky in the mirror direction (Schlick's approximation, C. Schlick, "An inexpensive BRDF model for physically-based rendering", 1994, with the mirror weight capped at 0.82), a sun glint, and ripples that drift with time. The mirror image is read from the sky table, so clouds do not appear in it. Beyond 3 km the shader uses the body colour and the horizon only. The sea beyond the coast uses the same class. A car in deep water is the business of the integration: `wsWaterLevel(x, z, h)` returns the surface height, and `wsClassify` returns `SURF_WATER`. Rivers are water where the ground is under the river's surface.

`docs/media/nature_lake.jpg` shows the largest lake: the sandy shore, the depth gradient and the sky mirrored in the middle. The bank on the near side is coarse because lakes follow the chunk grid.

Limit: at coarse levels of detail a steep bank spans one cell, which can stand up as a wall of ground colour. The seam test fixes the heights of shared vertices, so the geometry is not altered there.

## 10. Frame counter and performance overlay

`hud.world_perf` (F key). The maths: a ring of the last 120 frame times, a smoothed rate (exponential mean of the frame time with weight 0.1, so 1000 over it), the 1 percent low (1000 over the mean of the slowest two of 120 frames), the maximum, the mean and the deviation, and an exponential mean of each stage. The drawing is `wpfDraw(g, x, y, k)`: the rate in large type, the 1 percent low, a graph of the last 120 frames (green under 16.7 ms, amber under 25, red above, with a line at 60 fps), the five stages, the internal and output size, the draw distance, the quality scale, triangles, instances, chunks drawn and the pool use. Text is drawn at pixel sizes multiplied by the display scale, so on a Retina framebuffer each glyph is native.

`tests/nature/nature_test_perf.flow` checks the maths against known sequences: a steady 60 Hz gives 60.000 fps, a 1 percent low of 60 and no jitter; 20 ms gives 50 fps; 119 frames of 10 ms and one of 100 ms give a mean of 10.75 ms, a maximum of 100 ms, a 1 percent low of 55 ms (18.2 fps) and a mean rate that hides it; a ring of 130 samples keeps the last 120 with the right minimum, maximum and mean; the smoothing is half way after 7 frames and settled after 100; a window of 50 samples uses its single slowest frame; the toggle works; and the same checks reject a wrong frame rate.

Seen in a recorded frame (`docs/media/perf_overlay.jpg`; its PRESENT time of 25 ms is the recorder writing a PPM file) the overlay fits the panel at the Retina scale of the recorder. The recorder draws a bitmap font that is wider than the system font, and the layout was set with it.

## 11. Performance

The program is `tests/nature/nature_bench_frame.flow`. It moves the camera 0.7 m a frame over the road, so the chunk and tile generation of a drive is in the numbers. Times are the mean of 60 frames after 24, with 14 threads, in milliseconds. The before column is the commit before this branch (run in a worktree with the same program and a mesh radius of 130).

Views: 0 the long straight, 1 a forest hillside, 2 a forest road, 3 the aerial view.

| Size | View | Before mean | After mean | After p95 | After scene, transform, raster, resolve | After triangles | Instances |
|---|---|---|---|---|---|---|---|
| 1440 x 900 | 0 | 3.8 | 10.6 | 13.0 | 1.1, 1.2, 7.6, 0.8 | 125,892 | 18,434 |
| 1440 x 900 | 1 | 2.9 | 13.4 | 16.2 | 1.6, 1.2, 9.8, 0.8 | 180,561 | 14,624 |
| 1440 x 900 | 2 | 4.3 | 12.4 | 13.7 | 1.7, 1.2, 8.8, 0.8 | 159,876 | 13,676 |
| 1440 x 900 | 3 | 2.8 | 8.0 | 8.6 | 0.4, 1.2, 5.6, 0.8 | 289,454 | 176 |
| 2880 x 1800 | 0 | 8.2 | 33.0 | 42.3 | 1.1, 1.8, 27.7, 2.5 | 235,802 | 18,434 |
| 2880 x 1800 | 1 | 7.2 | 42.0 | 50.3 | 1.7, 1.7, 35.9, 2.8 | 325,206 | 14,624 |
| 2880 x 1800 | 2 | 8.0 | 49.2 | 59.4 | 2.2, 2.3, 41.4, 3.3 | 276,831 | 13,676 |
| 2880 x 1800 | 3 | 6.2 | 23.7 | 25.8 | 0.5, 2.0, 18.5, 2.7 | 445,128 | 176 |

What the stage split says. At 1440 x 900 the frame is 8 to 13 ms, so the window holds 60 frames a second. At 2880 x 1800 the frame is 24 to 49 ms and the raster stage 19 to 41 ms against 4 to 5 before. Taking the straight at 2880 x 1800, switching a feature off gives:

| Configuration | Raster stage (ms) |
|---|---|
| Everything | 29 |
| Ground detail off | 14 |
| Ground detail off and clouds on the coarse grid | 11.5 |
| No trees, shrubs or ground cover as well | 6.6 |

So the ground detail costs about 14 ms, the trees about 5 ms and the clouds about 2.5 ms of a native Retina frame, and the old frame was 5.2 ms. The per-pixel detail has a cost of about 50 ns a pixel on this busy machine, which at 4 million pixels is too much for a native frame. That was not brought under 16.7 ms.

### The quality scaler

The adaptive scaler in `drive.appview` already steps the internal resolution down from 1.0 to 0.65. Three cheaper controls now sit beside it:

| Control | What it trades |
|---|---|
| `wscSetQuality(detail, skyGrid)` | detail 2 to 1 drops the finest texture scale, 1 to 0 drops the ground detail, so the ground has only vertex colour. The sky grid of 2, 3 or 4 pixels sets the resolution of the clouds, which are soft |
| `woSetQuality(density, lodBias)` | the share of trees, shrubs and ground cover drawn and the pull-in of the mesh and impostor ranges. A bias of 0.7 draws the mesh to 105 m and the billboards to 1.1 km |
| Resolution | the existing 0.5 to 1.0 internal size |

At a window that gives 2400 or more pixels across, the example starts with the finest texture scale off. The scaler's first stage after the resolution floor takes the density to 0.65, the bias to 0.85 and the clouds to a 4 pixel grid. The second takes the density to 0.35, the bias to 0.7 and the ground detail off.

On the test machine a native Retina window is above the 16.7 ms budget. The scaler will settle at an internal scale of 0.65 to 0.8, which is 1.9 to 2.9 million pixels. That was predicted from the 1440 x 900 numbers and not measured in a live window.

## 12. Tests and commands

```
tools/run_nature_tests.sh            the new tests
tools/run_world_tests.sh             the existing world tests, all of which pass
flow run tests/nature/nature_bench_frame.flow     frame times
flow run tests/nature/nature_bench_chunk.flow     chunk times
flow run examples/world/nature_stills.flow        the stills, to scratch/nature_frames
python3 tools/nature_media.py scratch/nature_frames out/    convert to PNG
FLOW_GFX_RECORD_SCALE=2 flow record apps/drive/world_demo_replay.flow --frames 270 --out scratch/rec --gif docs/media/nature_drive.gif --stride 3 --fps 10 --width 480
```

The drive example needs a window: `flow gfx apps/drive/world_demo.flow`.

| Test | What it checks |
|---|---|
| `nature_clear_roads` | section 3 |
| `nature_test_assets` | every template builds, stays under 1,600 triangles, trees have a simpler level, an oak is 8 to 16 m, a poplar is taller and narrower than an oak |
| `nature_test_sky` | sun and moon geometry, the sky colours, the lamp ramp, the cost of `skyColor` |
| `nature_test_terrain` | peaks of 1,200 to 2,200 m, high ground for the snow line, steep faces, lakes, rivers, a flat start, determinism, no jump over 4 m in 1 m, a chunk under 1.2 ms |
| `nature_test_perf` | section 10 |

Two world tests changed. `test_polish_holes` painted the sky blue to find holes, which no longer works with a sky that varies. It paints it magenta through `rr_set_sky_debug`. `test_polish_shimmer` fixes the animation time, and its bound is 3.5 where it was 3.0, because the branching trees are taller and lighter: the first set of trees measured 0.95 per 10,000 pixels and the new ones 3.04.

## 13. Limits

What was not verified:

- A real window. Every picture and number comes from the headless recorder and the test programs. The cost of the present and of the compositor on a Retina panel is not in the frame times. The overlay was drawn in the recorder, whose font is wider than the system font.
- The adaptive scaler on the new frame. The resolution it reaches at native size was not measured.
- An idle machine. Every number was taken with a load average of 9 to 25.

What is simplified:

- Trees draw as meshes and billboards. A billboard has one shape per template and does not turn with the viewing angle, so a far tree looks the same from every side.
- There are no cast shadows from trees or buildings, only the soft blob under a tree and the cloud shadows on the ground.
- Rivers do not merge, can run across a slope and are blocked by a road fill, so a river ends at the embankment where a bridge would be.
- The road elevation still follows the ground and some mountain stretches exceed 10 percent. There are no bridges.
- The clouds are one layer. There is no cirrus layer and no volumetric lighting inside a cloud, only the thickness gradient toward the sun.
- Wet roads darken and have no mirror of the sky.
- Rain draws as streaks as before and does not wet leaves.
- The sky for reflections has no clouds.
- The moon and sun share one latitude and the clock has no equation of time.
- Headlights are the car module's. This module provides the rule.

Compiler problems found: none that needed a reproducer. A Flow static array may only hold primitives, so an array of template pointers had to be a pointer. A second declaration of a name in one function silently shadows the first and then fails in C with an array assignment error (found as `sl`). Redefinition is not reported by `flow run`; the recorder reports it.
