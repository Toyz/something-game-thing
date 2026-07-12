package engine

// Cheap, robust view-cone culling: approximate the camera frustum as a cone
// around the forward axis (widened to the frustum's diagonal half-angle plus a
// margin). Testing a chunk's bounding sphere against it skips everything behind
// or well outside the view — typically half+ of the loaded chunks.

import "core:math"
import rl "vendor:raylib"

Cull :: struct {
	pos:        rl.Vector3,
	fwd:        rl.Vector3,
	half_angle: f32,
}

cull_make :: proc(cam: rl.Camera3D, aspect: f32) -> Cull {
	half_v := cam.fovy * 0.5 * (math.PI / 180.0)
	tan_v := math.tan(half_v)
	tan_h := tan_v * aspect
	half_diag := math.atan(math.sqrt(tan_v * tan_v + tan_h * tan_h))
	return {cam.position, rl.Vector3Normalize(cam.target - cam.position), half_diag + 0.18}
}

// Is a bounding sphere (center, radius) inside the view cone?
cull_visible :: proc(c: Cull, center: rl.Vector3, radius: f32) -> bool {
	to := center - c.pos
	d := rl.Vector3Length(to)
	if d < radius + 4 do return true // camera on top of it
	a := math.acos(clamp(rl.Vector3DotProduct(to, c.fwd) / d, -1, 1))
	ang_r := math.asin(clamp(radius / d, 0, 1))
	return a - ang_r < c.half_angle
}
