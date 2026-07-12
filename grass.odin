package main

// Game-side grass: scatters tuft instances on grass tiles (deterministic per
// chunk) and draws the nearby chunks' instance arrays with the engine's grass
// renderer (GPU instancing — one draw call per chunk).

import "core:c"
import "core:math"
import rl "vendor:raylib"

import "engine"

GRASS_PER_CHUNK   :: 4500 // AAA-ish density; GPU-instanced so it's one draw/chunk
GRASS_DRAW_RADIUS :: 5    // instanced band; shader dither-fades the far edge (no pop)

draw_grass :: proc(
	g: engine.Grass,
	w: World,
	player_pos: rl.Vector3,
	time: f32,
	wind_bias: rl.Vector2,
	wind_strength: f32,
	light_dir: rl.Vector3,
	ambient: rl.Vector4,
	fog_color: rl.Vector3,
	fog_density: f32,
	sun_color: rl.Vector3,
	cull: engine.Cull,
) {
	engine.grass_update(g, time, wind_bias, wind_strength, light_dir, ambient, player_pos, fog_color, fog_density, sun_color)
	pc := world_chunk_of(player_pos.x, player_pos.z)
	for coord, ch in w.chunks {
		if abs(coord.x - pc.x) > GRASS_DRAW_RADIUS || abs(coord.y - pc.y) > GRASS_DRAW_RADIUS {
			continue
		}
		if len(ch.grass) == 0 do continue
		if !engine.cull_visible(cull, ch.center, ch.radius) do continue
		rl.DrawMeshInstanced(g.mesh, g.material, raw_data(ch.grass), c.int(len(ch.grass)))
	}
}

// Scatter grass on grass tiles (above shore, below the rock band, not steep).
scatter_grass :: proc(ch: ^Chunk, seed: i64) {
	r: engine.Rng
	r.state =
		u64(seed) ~
		(u64(u32(ch.coord.x)) * 0x27D4EB2F165667C5) ~
		(u64(u32(ch.coord.y)) * 0x94D049BB133111EB) ~
		0x5DEECE66D
	if r.state == 0 do r.state = 0xC0FFEE

	span := f32(CHUNK_SIZE) * CELL_SIZE
	ox := f32(ch.coord.x) * span
	oz := f32(ch.coord.y) * span

	for _ in 0 ..< GRASS_PER_CHUNK {
		wx := ox + engine.rng_f32(&r) * span
		wz := oz + engine.rng_f32(&r) * span
		h := height_at(wx, wz, seed)
		if h < WATER_LEVEL + 1.2 do continue
		if h > SNOW_LINE - 6 do continue
		// cheap 2-tap slope estimate (avoids the 4-sample surface_normal per blade)
		grad := max(abs(height_at(wx + 2, wz, seed) - h), abs(height_at(wx, wz + 2, seed) - h)) / 2
		if grad > 0.7 do continue
		// skip cave mouths — the ground is carved away here, grass would float
		if surface_open(wx, wz, h, seed) do continue
		if river_carve(wx, wz, seed) > 0.5 do continue // no grass in the river channel

		yaw := engine.rng_f32(&r) * math.TAU
		scale := 0.8 + engine.rng_f32(&r) * 0.7
		gy := ground_y(wx, wz, seed) // match the meshed surface so blades don't float
		m := rl.MatrixTranslate(wx, gy - 0.04, wz) * rl.MatrixRotateY(yaw) * rl.MatrixScale(scale, scale, scale)
		append(&ch.grass, m)
	}
}
