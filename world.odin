package main

// M2 — Bigger worlds via chunking. The terrain is split into fixed-size chunks
// streamed in/out around the player. This is where Odin's manual memory model
// pays off: GPU buffers are created and freed exactly when we decide, via
// UploadMesh / UnloadMesh.

import "core:math"
import "core:sync"
import rl "vendor:raylib"

import "engine"

LOAD_RADIUS :: 8 // chunks kept loaded in each direction (wide view; edge sits deeper in fog)

Chunk :: struct {
	coord:     [2]int,
	mesh:      rl.Mesh,
	water:     rl.Mesh, // per-chunk water surface (only if has_water)
	has_water: bool,
	center:    rl.Vector3, // bounding sphere for frustum culling
	radius:    f32,
	trees:     [dynamic]rl.Matrix, // per-instance transforms (M3)
	rocks:     [dynamic]rl.Matrix,
	grass:     [dynamic]rl.Matrix, // wind-animated grass tufts
}

World :: struct {
	seed:     i64,
	chunks:   map[[2]int]Chunk,
	streamer: Streamer, // background chunk builder (see streamer.odin)
}

init_world :: proc(seed: i64) -> World {
	w: World
	w.seed = seed
	w.chunks = make(map[[2]int]Chunk)
	return w
}

// Free everything a chunk owns (works whether or not its meshes were uploaded —
// rl.UnloadMesh frees the CPU arrays too, and no-ops on the zero GPU ids).
chunk_free :: proc(ch: Chunk) {
	rl.UnloadMesh(ch.mesh)
	if ch.has_water do rl.UnloadMesh(ch.water)
	delete(ch.trees)
	delete(ch.rocks)
	delete(ch.grass)
}

world_chunk_of :: proc(x, z: f32) -> [2]int {
	span := f32(CHUNK_SIZE) * CELL_SIZE
	return {int(math.floor(x / span)), int(math.floor(z / span))}
}

// Synchronously build + upload every chunk in range on the calling (main) thread.
// Used for the smoke screenshot, where we want a fully-populated world at a fixed
// frame rather than the progressive async fill of normal play.
world_preload :: proc(w: ^World, player_pos: rl.Vector3) {
	pc := world_chunk_of(player_pos.x, player_pos.z)
	for dz in -LOAD_RADIUS ..= LOAD_RADIUS {
		for dx in -LOAD_RADIUS ..= LOAD_RADIUS {
			coord := [2]int{pc.x + dx, pc.y + dz}
			if coord in w.chunks do continue
			ch := build_chunk_cpu(coord, w.seed)
			if ch.mesh.vertexCount > 0 do rl.UploadMesh(&ch.mesh, false)
			if ch.has_water do rl.UploadMesh(&ch.water, false)
			w.chunks[coord] = ch
		}
	}
}

// Each frame: hand the worker the nearest missing chunks to build, upload any it
// has finished (bounded per frame), and unload chunks that drifted out of range.
// The heavy generation happens on the worker (streamer.odin), so this never
// stalls the render loop.
update_chunks :: proc(w: ^World, player_pos: rl.Vector3) {
	s := &w.streamer
	pc := world_chunk_of(player_pos.x, player_pos.z)

	finished: [dynamic]Chunk
	defer delete(finished)

	// --- short lock: refill the (nearest-first) build queue + grab finished builds
	sync.mutex_lock(&s.mu)
	clear(&s.pending)
	ring_loop: for ring in 0 ..= LOAD_RADIUS {
		for dz in -ring ..= ring {
			for dx in -ring ..= ring {
				if max(abs(dx), abs(dz)) != ring do continue // only this ring's shell
				coord := [2]int{pc.x + dx, pc.y + dz}
				if coord in w.chunks do continue
				if s.has_building && coord == s.building do continue
				already := false
				for d in s.done do if d.coord == coord {already = true; break}
				if already do continue
				append(&s.pending, coord)
			}
		}
	}
	take := min(len(s.done), MAX_UPLOADS_PER_FRAME)
	for i in 0 ..< take do append(&finished, s.done[i])
	for _ in 0 ..< take do ordered_remove(&s.done, 0)
	sync.mutex_unlock(&s.mu)
	sync.cond_signal(&s.cv) // wake the worker if it was idle

	// --- upload finished builds (GPU calls, main thread only) ---
	for i in 0 ..< len(finished) {
		ch := finished[i] // mutable copy so UploadMesh can write back the GPU ids
		in_range := abs(ch.coord.x - pc.x) <= LOAD_RADIUS && abs(ch.coord.y - pc.y) <= LOAD_RADIUS
		if !in_range {
			chunk_free(ch) // player moved on before this built — discard it
			continue
		}
		if ch.mesh.vertexCount > 0 do rl.UploadMesh(&ch.mesh, false)
		if ch.has_water do rl.UploadMesh(&ch.water, false)
		w.chunks[ch.coord] = ch
	}

	// --- unload chunks that drifted out of range (1-chunk hysteresis) ---
	to_remove: [dynamic][2]int
	defer delete(to_remove)
	for coord, _ in w.chunks {
		if abs(coord.x - pc.x) > LOAD_RADIUS + 1 || abs(coord.y - pc.y) > LOAD_RADIUS + 1 {
			append(&to_remove, coord)
		}
	}
	for coord in to_remove {
		chunk_free(w.chunks[coord])
		delete_key(&w.chunks, coord)
	}
}

draw_world :: proc(w: World, lighting: engine.Lighting, cull: engine.Cull) {
	ident := rl.Matrix(1) // world coords are baked into the vertices
	for _, ch in w.chunks {
		if !engine.cull_visible(cull, ch.center, ch.radius) do continue
		rl.DrawMesh(ch.mesh, lighting.material, ident)
	}
}

SHADOW_CHUNK_RADIUS :: 5 // only cast shadows for chunks this close to the player

// Draw the shadow casters (terrain + props near the player) into the engine's
// sun depth map. Called from the renderer's shadow pass (which owns begin/end).
draw_shadow_casters :: proc(s: ^engine.Shadow, center: rl.Vector3, w: World, pr: Props) {
	pc := world_chunk_of(center.x, center.z)
	ident := rl.Matrix(1)
	for coord, ch in w.chunks {
		if abs(coord.x - pc.x) > SHADOW_CHUNK_RADIUS || abs(coord.y - pc.y) > SHADOW_CHUNK_RADIUS {
			continue
		}
		rl.DrawMesh(ch.mesh, s.depth_mat, ident)
		for m in ch.trees do rl.DrawMesh(pr.tree, s.depth_mat, m)
		for m in ch.rocks do rl.DrawMesh(pr.rock, s.depth_mat, m)
	}
}

destroy_world :: proc(w: ^World) {
	streamer_stop(&w.streamer) // join the worker before tearing down chunk state
	for _, ch in w.chunks {
		chunk_free(ch)
	}
	delete(w.chunks)
}
