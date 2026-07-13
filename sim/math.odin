package sim

// Small vector helpers. The sim uses plain [N]f32 (Odin arrays do component-wise
// math and .x/.y/.z access) so it has NO rendering/raylib dependency.

import "core:math"

vlen3 :: proc(v: [3]f32) -> f32 {
	return math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z)
}

norm3 :: proc(v: [3]f32) -> [3]f32 {
	l := vlen3(v)
	return l > 1e-6 ? v / l : v
}

smoothstep :: proc(e0, e1, x: f32) -> f32 {
	t := clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
}
