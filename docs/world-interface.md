# World interface

The vehicle code asks the world three questions: what is under the wheels, what is the air like
here, and which way does gravity pull. The calls live in `libraries/game-engine/src/world/interface.flow`. The adapter
that applies them to the existing vehicle model is `apps/drive/src/drive/worldlink.flow`. `libraries/vehicle-sim/src/vehicle` is
not edited.

## Calls

```
world_surface_at(x: f64, z: f64) -> WorldSurface
    { id: i32, frictionScale: f64, rollingResistance: f64, sinkage: f64, wetness: f64 }

world_air(x: f64, y: f64, z: f64, t: f64) -> WorldAir
    { density, temperature, pressure, windX, windY, windZ }

world_gravity(y: f64) -> f64
world_slope_gravity(x: f64, z: f64) -> WorldGravity
    { alongX, alongZ, normal, magnitude }
```

x and z are world metres, y is altitude above sea level in metres and t is world time in seconds.
The terrain height itself is `wtHeight(x, z)` in `world.terrain`. The calls read the current weather
(`world.weather`) and are safe from several threads while the weather is not being changed.

## Surfaces

`id` comes from the same classification that colours the ground (`wsClassify`), so the picture and
the tires agree. Friction scale is relative to dry asphalt, which is 1.0. The wet column is the
multiplier at wetness 1. Wetness runs from 0 to 1 and the scale is interpolated linearly. Snow and
ice ignore rain. Rolling resistance is an absolute coefficient. Sinkage is in metres.

| Surface | id | Dry scale | Wet factor | Rolling | Sinkage |
|---|---|---|---|---|---|
| Asphalt | 1 | 1.00 | 0.62 | 0.012 (0.014 wet) | 0 |
| Gravel | 3 | 0.72 | 0.85 | 0.025 | 0.010 |
| Dirt | 4 | 0.62 | 0.72 | 0.035 | 0.025 |
| Grass | 0 | 0.45 | 0.65 | 0.055 | 0.015 |
| Sand | 7 | 0.60 | 0.80 | 0.080 | 0.040 |
| Rock | 5 | 0.80 | 0.70 | 0.030 | 0 |
| Snow | 6 | 0.28 | 0.90 | 0.050 | 0.060 |
| Ice | 8 | 0.12 | 1.00 | 0.010 | 0 |
| Water | 9 | 0.20 | 1.00 | 0.300 | 0 |

## Atmosphere

Geopotential altitude h in metres, standard constants T0 = 288.15 K, p0 = 101325 Pa, lapse
L = 0.0065 K/m, R = 287.05287 J/(kg K), g0 = 9.80665 m/s2.

- Up to 11 km: T = T0 + dT - L h and p = (p0 + dP) (T / (T0 + dT))^(g0 / (R L)).
- 11 km to 20 km: T is constant and p = p11 exp(-g0 (h - 11000) / (R T)).
- Density is p / (R T). Speed of sound is sqrt(1.4 R T).

dT and dP are the weather offsets (`wwTempOffset`, `wwPressureOffset`). Values outside -500 m to
20 km are clamped. The tests compare against the published table at 0, 3, 5, 11 and 15 km within
0.1 percent.

## Wind

The mean wind blows toward `wwWindDir` in the x-z plane with the 10 m speed `wwWindSpeed`. The
speed at height z above the ground follows the log law u(z) = u10 ln(z / z0) / ln(10 / z0) with
z0 = 0.03 m, and z is floored at 0.5 m. Gusts multiply it by 1 + a G(t), where a is `wwGustAmount`
and G is a sum of three sinusoids of time with periods 7 s, 3.1 s and 1.3 s, weights 0.5, 0.3 and
0.2, so G stays in [-1, 1]. The wind is a function of position and time only, so a replay gives the
same gusts. Vertical wind is zero.

## Gravity

g(h) = g0 (R / (R + h))^2 with R = 6356766 m. On the ground the slope is s = (dh/dx, dh/dz) by
central differences, the unit normal is (-sx, 1, -sz) / S with S = sqrt(1 + sx^2 + sz^2), and
gravity (0, -g, 0) splits into a normal part g / S and a tangent part g sqrt(sx^2 + sz^2) / S.
`normal` is the first. The tangent part is returned as `alongX` and `alongZ`, pointing down the
fall line, so alongX^2 + alongZ^2 + normal^2 equals g^2 to rounding.

## The adapter

`wlStepWorld(s, p, u, terrain, dt, t)` replaces `vehicleStep` in a world drive loop.

1. The four wheel contact points are taken from the car pose and `world_surface_at` is called at
   each. The friction scales, rolling coefficients, sinkages and wetness are averaged.
2. `wlAdjust` returns a copy of the parameters with `tire.muX` and `tire.muY` multiplied by the
   mean friction scale, `tire.rollingResistance` set to the mean coefficient plus
   0.5 sinkage / radius, and `aero.airDensity` set from `world_air` at the car.
3. `vehicleStep` runs unchanged.
4. The velocity is corrected. The model computes drag from ground velocity v. The air-relative drag
   is aeroDrag(v - w), so the velocity changes by (aeroDrag(v - w) - aeroDrag(v)) dt / m with m the
   horizontal mass. Gravity changes by (9.80665 - g(y)) dt on the vertical velocity, because the
   model uses 9.80665 internally.

`wlNewTerrain(cx, cz)` builds a 161 by 161 window of 0.5 m cells (80 m) filled from `wtHeight`, so
the model drives on the world height function. Node heights are exact world heights. Between nodes
the model's bilinear sampling is used. `wlNeedsRecentre(t, x, z, margin)` reports when the car is
within margin metres of the window edge, and `wlRecentre(t, cx, cz)` refills the window and returns
the new one (about 26,000 height samples). `world_fill_terrain` is the same call.

## Tests

`tests/world/test_atmosphere.flow`, `test_surface.flow`, `test_gravity.flow` and
`test_vehicle_link.flow`. The link test brakes from 100 km/h with ABS on a flat plane at friction
scales 1.0 and 0.62 (stop distance ratio within 8 percent of 1 / 0.62), checks the adjusted drag
at 3000 m against the ISA density ratio, checks the wind term against a hand computation, and
integrates a free body in a steady wind against v(t) = w k w t / (1 + k w t).

## Limits

- One `TireParams` serves all four wheels, so the surfaces under the wheels are averaged. A car
  with two wheels on gravel and two on asphalt feels the mean.
- Wind and gravity enter as a velocity change after the step. Downforce and the brake and driveline
  models see ground speed.
- The sinkage term acts only as extra rolling resistance. The terrain is not lowered.
- Friction scale applies to peak friction. The slip curve shape is the one of the road tire.
