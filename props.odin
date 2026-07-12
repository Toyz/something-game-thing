package main

// M3 — Procedural props. Trees (box trunk + stacked cone canopy) and rocks (a
// faceted boulder) are built once from engine.Mesh_Builder, then scattered using
// the same height/slope data that colours the terrain. Placement is
// deterministic per chunk (a hashed xorshift seed), so a chunk looks identical
// every time it streams in.

import "core:math"
import rl "vendor:raylib"

import "engine"

TREES_PER_CHUNK  :: 9
ROCKS_PER_CHUNK  :: 5
PROP_DRAW_RADIUS :: 5 // props drawn per-instance, so bound how many chunks draw (farther -> more fog hides the edge)

Props :: struct {
	tree: rl.Mesh,
	rock: rl.Mesh,
}

init_props :: proc() -> Props {
	return {make_tree_mesh(), make_rock_mesh()}
}

// Per-instance DrawMesh, bounded to nearby chunks. (Grass, which needs far more
// instances, uses rl.DrawMeshInstanced instead.)
draw_props :: proc(pr: Props, w: World, lighting: engine.Lighting, player_pos: rl.Vector3, cull: engine.Cull) {
	pc := world_chunk_of(player_pos.x, player_pos.z)
	for coord, ch in w.chunks {
		if abs(coord.x - pc.x) > PROP_DRAW_RADIUS || abs(coord.y - pc.y) > PROP_DRAW_RADIUS {
			continue
		}
		if !engine.cull_visible(cull, ch.center, ch.radius) do continue
		for m in ch.trees do rl.DrawMesh(pr.tree, lighting.material, m)
		for m in ch.rocks do rl.DrawMesh(pr.rock, lighting.material, m)
	}
}

destroy_props :: proc(pr: Props) {
	rl.UnloadMesh(pr.tree)
	rl.UnloadMesh(pr.rock)
}

// ---- placement ------------------------------------------------------------

scatter_props :: proc(ch: ^Chunk, seed: i64) {
	r: engine.Rng
	r.state =
		u64(seed) ~
		(u64(u32(ch.coord.x)) * 0x9E3779B97F4A7C15) ~
		(u64(u32(ch.coord.y)) * 0xD1B54A32D192ED03) ~
		0xA5A5A5A5A5A5A5A5
	if r.state == 0 do r.state = 0xDEADBEEF

	span := f32(CHUNK_SIZE) * CELL_SIZE
	ox := f32(ch.coord.x) * span
	oz := f32(ch.coord.y) * span

	scatter_kind(ch, seed, &r, ox, oz, span, TREES_PER_CHUNK, true)
	scatter_kind(ch, seed, &r, ox, oz, span, ROCKS_PER_CHUNK, false)
}

scatter_kind :: proc(ch: ^Chunk, seed: i64, r: ^engine.Rng, ox, oz, span: f32, count: int, is_tree: bool) {
	for _ in 0 ..< count {
		wx := ox + engine.rng_f32(r) * span
		wz := oz + engine.rng_f32(r) * span
		h := height_at(wx, wz, seed)
		slope := 1 - surface_normal(wx, wz, seed).y

		sink: f32
		if is_tree {
			if h < WATER_LEVEL + 1.3 do continue // keep trees clear of the shoreline
			if slope > 0.30 do continue           // trees only on gentle ground
			if h > SNOW_LINE do continue           // and below the snow line
			sink = 0.25                            // bury the base so it never floats on slopes
		} else {
			if h < WATER_LEVEL + 0.4 do continue
			if slope > 0.75 do continue            // rocks tolerate steeper faces
			sink = 0.15
		}

		// don't place props over a cave mouth — the ground here is carved away,
		// so they'd float in mid-air above the opening.
		if surface_open(wx, wz, h, seed) do continue
		if river_carve(wx, wz, seed) > 0.5 do continue // keep props out of river channels

		yaw := engine.rng_f32(r) * math.TAU
		scale := 0.8 + engine.rng_f32(r) * 0.6
		gy := ground_y(wx, wz, seed) // match the meshed surface so props don't float
		m := rl.MatrixTranslate(wx, gy - sink, wz) * rl.MatrixRotateY(yaw) * rl.MatrixScale(scale, scale, scale)
		if is_tree {
			append(&ch.trees, m)
		} else {
			append(&ch.rocks, m)
		}
	}
}

// ---- code-built meshes ----------------------------------------------------

make_tree_mesh :: proc() -> rl.Mesh {
	mb: engine.Mesh_Builder
	defer engine.mb_destroy(&mb)
	BROWN := rl.Color{92, 64, 41, 255}
	GREEN := rl.Color{38, 104, 46, 255}
	DARK  := rl.Color{28, 84, 38, 255}
	tr := f32(0.35)
	engine.mb_box(&mb, {-tr, 0, -tr}, {tr, 3.2, tr}, BROWN)  // trunk (~3.2 tall)
	// stacked canopy cones -> a fuller, taller tree that towers over the player
	engine.mb_cone(&mb, {0, 2.2, 0}, 2.2, 3.4, 7, DARK)
	engine.mb_cone(&mb, {0, 3.6, 0}, 1.7, 3.0, 7, GREEN)
	engine.mb_cone(&mb, {0, 5.0, 0}, 1.1, 2.6, 7, GREEN)
	return engine.mb_to_mesh(&mb)
}

// Deterministic value hash in [0,1) — shared boulder vertices perturb
// identically (no cracks between facets).
hash3 :: proc(p: rl.Vector3) -> f32 {
	v := math.sin(p.x * 12.9898 + p.y * 78.233 + p.z * 37.719) * 43758.5453
	return v - math.floor(v)
}

rock_point :: proc(d: rl.Vector3) -> rl.Vector3 {
	r := 0.42 * (0.70 + 0.60 * hash3(d * 3.3))
	p := d * r
	p.y = p.y * 0.78 + 0.30 // flatten and lift so it rests on the ground
	return p
}

rock_face :: proc(mb: ^engine.Mesh_Builder, a, b, cc: rl.Vector3, depth: int) {
	if depth == 0 {
		pa := rock_point(a)
		pb := rock_point(b)
		pc := rock_point(cc)
		base := 92 + int(hash3(pa + pb + pc) * 26)
		col := rl.Color{u8(base), u8(base - 6), u8(base - 12), 255}
		engine.mb_tri(mb, pa, pb, pc, col, {0, 0.30, 0})
		return
	}
	ab := rl.Vector3Normalize((a + b) * 0.5)
	bc := rl.Vector3Normalize((b + cc) * 0.5)
	ca := rl.Vector3Normalize((cc + a) * 0.5)
	rock_face(mb, a, ab, ca, depth - 1)
	rock_face(mb, ab, b, bc, depth - 1)
	rock_face(mb, ca, bc, cc, depth - 1)
	rock_face(mb, ab, bc, ca, depth - 1)
}

make_rock_mesh :: proc() -> rl.Mesh {
	mb: engine.Mesh_Builder
	defer engine.mb_destroy(&mb)
	// octahedron base, subdivided twice -> 128 faceted triangles
	v := [6]rl.Vector3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
	faces := [8][3]int {
		{0, 2, 4}, {2, 1, 4}, {1, 3, 4}, {3, 0, 4},
		{2, 0, 5}, {1, 2, 5}, {3, 1, 5}, {0, 3, 5},
	}
	for f in faces {
		rock_face(&mb, v[f[0]], v[f[1]], v[f[2]], 2)
	}
	return engine.mb_to_mesh(&mb)
}
