package main

// Foundation: the terrain is generated purely from `height_at`. The *shape*
// (mesh) and any *simulation* (player ground-snap, prop placement) all sample
// the same function, so they can never disagree — that is the core trick behind
// procedural worlds.

import "core:math"
import "core:math/noise"
import rl "vendor:raylib"

CHUNK_SIZE   :: 32              // cells per side of a chunk
CELL_SIZE    :: f32(1.0)        // world units per cell
WATER_LEVEL  :: f32(0.0)        // sea level (see water.odin)
SNOW_LINE    :: f32(42.0)       // height above which snow appears

// Terrain = a big low-frequency continent shape + fBm detail + a positive land
// bias so most of the map is above water. Amplitudes are large (mountains up to
// ~70 units) so a ~1.7-unit player feels small against the landscape.
CONT_FREQ    :: f64(1.0 / 750.0) // continent wavelength (huge)
CONT_SCALE   :: f32(44.0)        // continent amplitude (dominant, tall ranges)
BASE_FREQ    :: f64(1.0 / 150.0) // detail wavelength (hills/ridges)
DETAIL_SCALE :: f32(22.0)        // detail amplitude
LAND_BIAS    :: f32(11.0)        // shift up -> land-dominant, but keep real seas & lakes
OCTAVES      :: 6
LAKE_FREQ    :: f64(1.0 / 260.0) // inland lake basin wavelength

// Deterministic BASE terrain height — the raw landscape with NO rivers carved in.
// River tracing samples this (so the carve never recurses through itself).
base_height_at :: proc(x, z: f32, seed: i64) -> f32 {
	// continents: a single very-low-frequency shape defines land vs sea
	cont := noise.noise_2d(seed, {f64(x) * CONT_FREQ, f64(z) * CONT_FREQ})

	// detail: fBm hills and mountains layered on top
	amp:  f64 = 1
	freq: f64 = BASE_FREQ
	sum:  f64 = 0
	norm: f64 = 0
	for oct in 0 ..< OCTAVES {
		n := noise.noise_2d(seed + i64(oct + 1) * 1013, {f64(x) * freq, f64(z) * freq})
		sum += amp * f64(n)
		norm += amp
		amp *= 0.5
		freq *= 2.0
	}
	detail := f32(sum / norm)

	h := f32(cont) * CONT_SCALE + detail * DETAIL_SCALE + LAND_BIAS

	// Inland lakes: a separate low-frequency mask smoothly carves basins that dip
	// below sea level, so the global water plane fills them as lakes/ponds.
	lk := noise.noise_2d(seed + 4242, {f64(x) * LAKE_FREQ, f64(z) * LAKE_FREQ})
	lake_amt := clamp((f32(-lk) - 0.30) / 0.35, 0, 1) // >0 where lk < -0.30
	h += (-6.0 - h) * (lake_amt * 0.9)                // pull toward -6 in lake centres

	return h
}

// The VISIBLE terrain height: base landscape minus any river channel carved through
// it. Everything downstream — meshing, collision, prop/grass placement, water —
// samples this, so the world actually has river valleys.
height_at :: proc(x, z: f32, seed: i64) -> f32 {
	return base_height_at(x, z, seed) - river_carve(x, z, seed)
}

// Height of the DRAWN terrain surface at (x,z). The Surface-Nets mesh samples the
// field on a VOXEL grid and triangulates between those samples, so the visible
// ground follows the BILINEAR interpolation of height_at on that grid — not the
// exact height_at (which sits above the mesh on ridges). Props/grass snap to this
// so they rest on the mesh instead of floating. Cheap: 4 heightmap taps.
ground_y :: proc(x, z: f32, seed: i64) -> f32 {
	v :: VOXEL
	gx := math.floor(x / v) * v
	gz := math.floor(z / v) * v
	fx := (x - gx) / v
	fz := (z - gz) / v
	h00 := height_at(gx, gz, seed)
	h10 := height_at(gx + v, gz, seed)
	h01 := height_at(gx, gz + v, seed)
	h11 := height_at(gx + v, gz + v, seed)
	a := h00 + (h10 - h00) * fx
	b := h01 + (h11 - h01) * fx
	return a + (b - a) * fz
}

// Surface normal via central differences of `height_at`. slope := 1 - n.y.
surface_normal :: proc(x, z: f32, seed: i64) -> rl.Vector3 {
	e := CELL_SIZE
	hL := height_at(x - e, z, seed)
	hR := height_at(x + e, z, seed)
	hD := height_at(x, z - e, seed)
	hU := height_at(x, z + e, seed)
	return rl.Vector3Normalize({hL - hR, 2 * e, hD - hU})
}

// Height/slope colour bands. The same thresholds gate prop placement (M3).
terrain_color :: proc(height, slope: f32) -> rl.Color {
	SEABED := rl.Color{120, 112, 84, 255} // muted sandy floor under the water
	SAND   := rl.Color{198, 182, 132, 255}
	GRASS  := rl.Color{74, 140, 58, 255}
	ROCK   := rl.Color{110, 104, 96, 255}
	SNOW   := rl.Color{238, 242, 248, 255}
	if height < WATER_LEVEL - 0.4 do return SEABED // underwater -> dark, not bright sand
	if height < WATER_LEVEL + 1.2 do return SAND   // thin beach at the waterline
	// snow caps win on high ground — only sheer cliffs stay bare rock up there, so
	// the mountain tops actually read as snow-capped, not grey.
	if height > SNOW_LINE do return slope > 0.95 ? ROCK : SNOW
	if slope > 0.72 do return ROCK                 // steep cliffs at lower altitude
	if height > SNOW_LINE - 7 do return ROCK       // bare rock band just below the snow
	return GRASS
}

// The terrain mesh is now built volumetrically (density + Surface Nets) so it
// can have caves and overhangs — see build_chunk_mesh in caves.odin.
