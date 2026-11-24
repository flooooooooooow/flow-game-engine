# World API

`libraries/physics/src/physics/world.flow`. A `World` is a plain value that holds raw buffers sized when it is
created. Functions take `ptr<World>`, so a caller keeps the world in a `let mut` and passes
`&w`.

```
import physics.world { World, world_new, world_step, world_add_body, world_add_static, world_pos }
import physics.shapes { shape_sphere, shape_plane }

let mut w: World = world_new(256, 64)
world_add_static(&w, shape_plane(vec3(0.0, 1.0, 0.0), 0.0), vec3_zero(), quat_identity())
let ball: i32 = world_add_body(&w, shape_sphere(0.5), vec3(0.0, 3.0, 0.0), quat_identity(), 1.0)
for i in 0 to 240 {
    world_step(&w, 1.0 / 120.0)
}
let p: Vec3 = world_pos(&w, ball)
```

Bodies and joints are addressed by the index the add function returns. SI units throughout.
The world is y up with gravity (0, -9.81, 0) by default.

## Creating the world

| Function | Purpose |
| --- | --- |
| `world_new(max_bodies, max_joints) -> World` | Allocates every buffer. The capacities are fixed. |
| `world_set_gravity(w, g)` | Gravity vector. |

Fields of `World` that a caller may set after creation: `velocity_iters` (20),
`position_iters` (4), `restitution_threshold` (1.0 m/s), `slop` (0.005 m), `erp` (0.2),
`joint_erp` (0.2), `sleeping_enabled` (1), `sleep_lin` (0.08 m/s), `sleep_ang` (0.15 rad/s),
`sleep_after` (0.5 s), `aabb_margin` (0.02 m).

## Bodies

| Function | Purpose |
| --- | --- |
| `world_add_body(w, shape, pos, rot, density) -> i32` | Dynamic body of uniform density. Returns -1 when the world is full. |
| `world_add_body_mass(w, shape, pos, rot, mass) -> i32` | Dynamic body with a given mass. |
| `world_add_static(w, shape, pos, rot) -> i32` | Static body. Planes and heightfields are static only. |
| `world_set_pose`, `world_set_lin_vel`, `world_set_ang_vel` | Set state. Each wakes the body. |
| `world_set_material(w, id, friction, restitution)` | Defaults are 0.5 and 0. Static bodies default to friction 0.6. |
| `world_set_damping(w, id, linear, angular)` | Velocity decay rates in 1/s. |
| `world_set_gravity_scale(w, id, s)` | Scales gravity for one body. |
| `world_set_group(w, id, group)` | Bodies with the same non-zero group do not collide. |
| `world_set_user(w, id, user)` | An integer the caller can use to tag a body. |

Pair friction is the geometric mean of the two bodies, `sqrt(fa * fb)`. Pair restitution is the
larger of the two.

## Forces

Forces and torques accumulate and are applied on the next `world_step`, then cleared.

| Function | Purpose |
| --- | --- |
| `world_apply_force(w, id, f)` | Force through the centre of mass. |
| `world_apply_force_at(w, id, f, p)` | Force at world point p, with the torque (p - centre) x f. |
| `world_apply_torque(w, id, t)` | Torque. |
| `world_apply_impulse_at(w, id, j, p)` | Immediate velocity change. |

## Stepping

| Function | Purpose |
| --- | --- |
| `world_step(w, dt)` | One step. Use 1/60 or smaller. The solver is tuned for 1/240 to 1/60. |
| `world_step_frame(w, frame_dt, substeps)` | `substeps` steps of `frame_dt / substeps`. |

Stepping is deterministic. Every loop runs in index order, pairs are sorted by key before they
are used, and no step reads a clock or a random source. Two worlds built the same way and
stepped the same way have the same bits. `tests/determinism.flow` compares a 600 step scene
step by step, and a second process run gives the same hash.

## Joints

All anchors and axes are given in world coordinates at creation, and the joint takes the pose
at creation as its zero. Bodies joined by a joint do not collide with each other.

| Function | Purpose |
| --- | --- |
| `world_add_ball_joint(w, a, b, anchor) -> i32` | Anchors coincide. |
| `world_add_hinge_joint(w, a, b, anchor, axis) -> i32` | Ball joint plus parallel axes. |
| `world_add_distance_joint(w, a, b, anchor_a, anchor_b) -> i32` | Fixed distance between two points. |
| `world_add_suspension(w, chassis, hub, mount, hub_point, slide_axis, axle, stiffness, damping) -> i32` | Hub slides along `slide_axis` on a spring and damper, keeps its axle parallel to the chassis axle, spins freely. |
| `world_joint_set_limits(w, j, lo, hi)` | Hinge angle in radians, or suspension slide distance in metres. |
| `world_joint_set_motor(w, j, speed, max_torque)` | Motor about the hinge axis or the suspension axle. |
| `world_joint_set_spring(w, j, stiffness, damping, rest)` | Suspension spring. |
| `world_joint_angle(w, j)`, `world_joint_slide(w, j)` | Current hinge angle, current slide. |

A joint may join a dynamic body to a static one. Pass the static body as `a`.

## Queries

| Function | Returns |
| --- | --- |
| `world_pos`, `world_rot`, `world_lin_vel`, `world_ang_vel`, `world_transform` | Body state. |
| `world_mass`, `world_is_sleeping`, `world_body_count`, `world_friction` | Body properties. |
| `world_point_velocity(w, id, p)` | Velocity of the material point of a body at world point p. |
| `world_contact_count(w)` | Contact points produced by the last step. |
| `world_contact(w, idx) -> ContactInfo` | Bodies, normal (from a to b), point, depth, normal impulse and friction impulse of one point. |
| `world_raycast(w, origin, dir, max_t, ignore) -> WorldRayHit` | Nearest hit along a unit ray. `ignore` is a body index to skip, or -1. |
| `world_kinetic_energy`, `world_potential_energy` | Energy of dynamic bodies. Potential is measured from the origin. |
| `world_linear_momentum`, `world_angular_momentum` | Totals. Angular momentum is about the origin. |
| `world_state_hash(w) -> i64` | Hash of the bits of every body's pose and velocity. |

## Shapes

`libraries/physics/src/physics/shapes.flow`: `shape_sphere(r)`, `shape_box(hx, hy, hz)`,
`shape_capsule(r, half_height)` with its axis along local y, `shape_plane(normal, offset)`, and
`shape_heightfield(nx, nz, cell, ox, oz)` with `hf_set` and `hf_finalize`. A plane lies in the
body's local frame, so a static plane body with a rotation is a ramp. A heightfield also lies in
its body's frame.

## Sleeping

A body falls asleep when it and every body it touches or is joined to has stayed below the
sleep speeds for `sleep_after` seconds. A sleeping body costs a bounds check and a place in the
sweep. It wakes when an awake body touches it, when a joined body is awake, or when the caller
sets its state or applies a force. A sleeping island wakes one body per step along a chain of
contacts.
