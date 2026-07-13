package sim

// The terrain field: a continuous, deterministic height function of (x,z). It is
// the base landscape the fluid simulation runs ON. Pure — sampled anywhere by the
// mesher, the camera, and the fluid. (A voxel/SDF layer for caves comes later.)

import "core:math/noise"

CONT_FREQ    :: f64(1.0 / 750.0) // continent wavelength
CONT_SCALE   :: f32(46.0)
DETAIL_FREQ  :: f64(1.0 / 150.0) // hills/ridges
DETAIL_SCALE :: f32(23.0)
LAND_BIAS    :: f32(11.0) // land-dominant, but real seas + lakes
OCTAVES      :: 6
LAKE_FREQ    :: f64(1.0 / 260.0)

SNOW_LINE :: f32(42.0)

// Base landscape — pure noise, no erosion. River tracing / caching use this.
terrain_base :: proc(w: ^World, x, z: f32) -> f32 {
	s := w.seed
	cont := noise.noise_2d(s, {f64(x) * CONT_FREQ, f64(z) * CONT_FREQ})

	amp, freq: f64 = 1, DETAIL_FREQ
	sum, norm: f64 = 0, 0
	for o in 0 ..< OCTAVES {
		n := noise.noise_2d(s + i64(o + 1) * 1013, {f64(x) * freq, f64(z) * freq})
		sum += amp * f64(n)
		norm += amp
		amp *= 0.5
		freq *= 2
	}
	detail := f32(sum / norm)

	h := f32(cont) * CONT_SCALE + detail * DETAIL_SCALE + LAND_BIAS

	// inland lake basins dip below sea level so the sea fills them
	lk := noise.noise_2d(s + 4242, {f64(x) * LAKE_FREQ, f64(z) * LAKE_FREQ})
	lake := clamp((f32(-lk) - 0.30) / 0.35, 0, 1)
	h += (-6.0 - h) * (lake * 0.9)
	return h
}

// The VISIBLE terrain: base landscape + the erosion the fluid sim has cut into it
// (river channels, canyons). Everything downstream — meshing, collision, the water
// surface — samples this, so the world is literally shaped by the water.
terrain_height :: proc(w: ^World, x, z: f32) -> f32 {
	return terrain_base(w, x, z) + fluid_erosion(w, x, z)
}

terrain_normal :: proc(w: ^World, x, z: f32) -> [3]f32 {
	e :: f32(1.0)
	hl := terrain_height(w, x - e, z)
	hr := terrain_height(w, x + e, z)
	hd := terrain_height(w, x, z - e)
	hu := terrain_height(w, x, z + e)
	return norm3({hl - hr, 2 * e, hd - hu})
}

// Height/slope colour bands (returned 0..1 RGB). slope = 1 - normal.y.
terrain_color :: proc(h, slope: f32) -> [3]f32 {
	seabed := [3]f32{0.47, 0.44, 0.33}
	sand := [3]f32{0.78, 0.71, 0.52}
	grass := [3]f32{0.29, 0.55, 0.23}
	rock := [3]f32{0.43, 0.41, 0.38}
	snow := [3]f32{0.93, 0.95, 0.97}
	if h < WORLD_SEA_LEVEL - 0.4 do return seabed
	if h < WORLD_SEA_LEVEL + 1.2 do return sand
	if h > SNOW_LINE do return slope > 0.95 ? rock : snow
	if slope > 0.72 do return rock
	if h > SNOW_LINE - 7 do return rock
	return grass
}
