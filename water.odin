package main

// Game-side water: builds each chunk's water surface from the terrain height
// (per-chunk, tied to loaded terrain — no water over unloaded void; lakes and
// oceans are the same thing) and draws the loaded chunks' water meshes with the
// engine's water renderer. The engine owns the ocean shader/material.

import "core:c"
import rl "vendor:raylib"

import "engine"

WATER_QUAD :: 2 // terrain cells per water quad (2 -> ~2-unit quads)

// Build a chunk's water surface: an up-facing quad at sea level over every cell
// that has a submerged corner, with per-vertex depth baked into texcoord.x.
// Returns has_water=false (and a zero mesh) if the chunk is entirely dry.
build_chunk_water :: proc(cx, cz: int, seed: i64) -> (mesh: rl.Mesh, has_water: bool) {
	push :: proc(pos, dep: ^[dynamic]f32, x, y, z, depth: f32) {
		append(pos, x, y, z)
		append(dep, depth)
	}
	wn := CHUNK_SIZE / WATER_QUAD + 1
	step := f32(WATER_QUAD) * CELL_SIZE
	ox := f32(cx * CHUNK_SIZE) * CELL_SIZE
	oz := f32(cz * CHUNK_SIZE) * CELL_SIZE

	heights := make([]f32, wn * wn) // carved terrain height (== height_at)
	rsurf := make([]f32, wn * wn)   // river water-surface height (bank edge if dry)
	rdep := make([]f32, wn * wn)    // river water depth here (>0 == river water)
	defer delete(heights)
	defer delete(rsurf)
	defer delete(rdep)
	for r in 0 ..< wn {
		for col in 0 ..< wn {
			x := ox + f32(col) * step
			z := oz + f32(r) * step
			bed := height_at(x, z, seed) // carved terrain (channel bed)
			heights[r * wn + col] = bed
			sy, _, inch := river_surf(x, z, seed)
			if inch && sy > WATER_LEVEL + 0.2 && sy > bed {
				rsurf[r * wn + col] = sy
				rdep[r * wn + col] = sy - bed // water over the bed
			} else {
				rsurf[r * wn + col] = bed // bank -> quad edge sits on the bed
				rdep[r * wn + col] = -1
			}
		}
	}

	pos: [dynamic]f32
	dep: [dynamic]f32
	defer delete(pos)
	defer delete(dep)
	for r in 0 ..< wn - 1 {
		for col in 0 ..< wn - 1 {
			i00 := r * wn + col
			i01 := r * wn + col + 1
			i10 := (r + 1) * wn + col
			i11 := (r + 1) * wn + col + 1
			x0 := ox + f32(col) * step
			x1 := x0 + step
			z0 := oz + f32(r) * step
			z1 := z0 + step

			// --- sea/lake water at WATER_LEVEL over any submerged corner ---
			h00 := heights[i00];h01 := heights[i01];h10 := heights[i10];h11 := heights[i11]
			if !(h00 >= WATER_LEVEL && h01 >= WATER_LEVEL && h10 >= WATER_LEVEL && h11 >= WATER_LEVEL) {
				has_water = true
				W :: WATER_LEVEL
				push(&pos, &dep, x0, W, z0, W - h00)
				push(&pos, &dep, x0, W, z1, W - h10)
				push(&pos, &dep, x1, W, z0, W - h01)
				push(&pos, &dep, x1, W, z0, W - h01)
				push(&pos, &dep, x0, W, z1, W - h10)
				push(&pos, &dep, x1, W, z1, W - h11)
			}

			// --- river water filling carved channels (monotonic surface) ---
			// per-corner y from river_surf; dry-bank corners sit on the bed with
			// depth<0 so the shader discards them -> clean water/bank edge.
			d00 := rdep[i00];d01 := rdep[i01];d10 := rdep[i10];d11 := rdep[i11]
			if d00 > 0 || d01 > 0 || d10 > 0 || d11 > 0 {
				has_water = true
				push(&pos, &dep, x0, rsurf[i00], z0, d00)
				push(&pos, &dep, x0, rsurf[i10], z1, d10)
				push(&pos, &dep, x1, rsurf[i01], z0, d01)
				push(&pos, &dep, x1, rsurf[i01], z0, d01)
				push(&pos, &dep, x0, rsurf[i10], z1, d10)
				push(&pos, &dep, x1, rsurf[i11], z1, d11)
			}
		}
	}
	if !has_water do return

	n := len(pos) / 3
	mesh.vertexCount = c.int(n)
	mesh.triangleCount = c.int(n / 3)
	mesh.vertices = cast([^]f32)rl.MemAlloc(c.uint(len(pos) * size_of(f32)))
	mesh.texcoords = cast([^]f32)rl.MemAlloc(c.uint(n * 2 * size_of(f32)))
	for i in 0 ..< len(pos) do mesh.vertices[i] = pos[i]
	for i in 0 ..< n {
		mesh.texcoords[i * 2 + 0] = dep[i]
		mesh.texcoords[i * 2 + 1] = 0
	}
	// not uploaded here — built on the worker thread; main thread uploads.
	return
}

draw_water :: proc(
	wt: engine.Water,
	w: World,
	time: f32,
	light_dir, view_pos, sky, sun_color: rl.Vector3,
	wave_scale, tide: f32,
	wind_dir: rl.Vector2,
	wetness: f32,
	cull: engine.Cull,
) {
	engine.water_update(wt, time, light_dir, view_pos, sky, sun_color, wave_scale, tide, wind_dir, wetness)
	ident := rl.Matrix(1)
	rl.BeginBlendMode(.ALPHA)
	for _, ch in w.chunks {
		if !ch.has_water do continue
		if !engine.cull_visible(cull, ch.center, ch.radius) do continue
		rl.DrawMesh(ch.water, wt.material, ident)
	}
	rl.EndBlendMode()
}

// The cave water table: is a point below sea level actually filled with seawater?
// The test is whether OPEN WATER sits directly above it — i.e. the column from
// the point straight up to sea level is unobstructed (all air/void). That is true
// for the open sea and for basins/mouths open to the surface, but FALSE for an
// enclosed cave with a rock roof (there's solid overhead), so roofed caves stay
// dry and explorable no matter how close to the coast they are.
water_table :: proc(x, y, z: f32, seed: i64) -> bool {
	if y >= WATER_LEVEL do return false
	for yy := y + 0.5; yy < WATER_LEVEL; yy += 1.0 {
		if density(x, yy, z, seed) > 0 do return false // rock overhead -> enclosed -> dry
	}
	return true // open water column above -> flooded
}
