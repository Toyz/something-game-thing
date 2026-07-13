package main

// Chunk streaming — VIEWS into the sim. Meshes are DERIVED from sim.terrain_height
// (and, later, the fluid grid); chunks never author state. Loaded/unloaded around
// the camera, a bounded number built per frame.

import "core:c"
import "core:math"
import rl "vendor:raylib"

import "sim"

CHUNK     :: 32 // world units per chunk side
LOAD_R    :: 8  // chunks kept loaded in each direction
MAX_BUILD :: 4  // chunks meshed per frame (spread the cost)
WATER_STEP :: 1 // world units per water quad (finer than the fluid grid -> smooth edges via bilinear)

Chunk :: struct {
	coord:     [2]int,
	terr:      rl.Mesh,
	water:     rl.Mesh,
	has_water: bool,
	center:    rl.Vector3,
	radius:    f32,
}

Chunks :: struct {
	m: map[[2]int]Chunk,
}

chunks_init :: proc(c: ^Chunks) {c.m = make(map[[2]int]Chunk)}

chunks_destroy :: proc(c: ^Chunks) {
	for _, ch in c.m {chunk_free(ch)}
	delete(c.m)
}

chunk_free :: proc(ch: Chunk) {
	rl.UnloadMesh(ch.terr)
	if ch.has_water do rl.UnloadMesh(ch.water)
}

chunk_of :: proc(x, z: f32) -> [2]int {
	return {int(math.floor(x / f32(CHUNK))), int(math.floor(z / f32(CHUNK)))}
}

chunks_stream :: proc(c: ^Chunks, w: ^sim.World, cam: rl.Vector3) {
	pc := chunk_of(cam.x, cam.z)
	builds := 0
	loop: for ring in 0 ..= LOAD_R {
		for dz in -ring ..= ring {
			for dx in -ring ..= ring {
				if max(abs(dx), abs(dz)) != ring do continue
				if builds >= MAX_BUILD do break loop
				co := [2]int{pc.x + dx, pc.y + dz}
				if co in c.m do continue
				c.m[co] = build_chunk(w, co)
				builds += 1
			}
		}
	}

	rem: [dynamic][2]int
	defer delete(rem)
	for co, _ in c.m {
		if abs(co.x - pc.x) > LOAD_R + 1 || abs(co.y - pc.y) > LOAD_R + 1 do append(&rem, co)
	}
	for co in rem {
		chunk_free(c.m[co])
		delete_key(&c.m, co)
	}
}

build_chunk :: proc(w: ^sim.World, co: [2]int) -> Chunk {
	ch: Chunk
	ch.coord = co
	ox := f32(co.x * CHUNK)
	oz := f32(co.y * CHUNK)
	N :: CHUNK
	nv := (N + 1) * (N + 1)

	mesh: rl.Mesh
	mesh.vertexCount = c.int(nv)
	mesh.triangleCount = c.int(N * N * 2)
	mesh.vertices = cast([^]f32)rl.MemAlloc(c.uint(nv * 3 * size_of(f32)))
	mesh.normals = cast([^]f32)rl.MemAlloc(c.uint(nv * 3 * size_of(f32)))
	mesh.colors = cast([^]u8)rl.MemAlloc(c.uint(nv * 4))
	mesh.indices = cast([^]u16)rl.MemAlloc(c.uint(N * N * 6 * size_of(u16)))

	for r in 0 ..= N {
		for col in 0 ..= N {
			x := ox + f32(col)
			z := oz + f32(r)
			h := sim.terrain_height(w, x, z)
			n := sim.terrain_normal(w, x, z)
			rgb := sim.terrain_color(h, 1 - n.y)
			i := r * (N + 1) + col
			mesh.vertices[i * 3] = x;mesh.vertices[i * 3 + 1] = h;mesh.vertices[i * 3 + 2] = z
			mesh.normals[i * 3] = n.x;mesh.normals[i * 3 + 1] = n.y;mesh.normals[i * 3 + 2] = n.z
			mesh.colors[i * 4] = u8(rgb.r * 255)
			mesh.colors[i * 4 + 1] = u8(rgb.g * 255)
			mesh.colors[i * 4 + 2] = u8(rgb.b * 255)
			mesh.colors[i * 4 + 3] = 255
		}
	}
	ii := 0
	for r in 0 ..< N {
		for col in 0 ..< N {
			a := u16(r * (N + 1) + col)
			b := u16(r * (N + 1) + col + 1)
			d := u16((r + 1) * (N + 1) + col)
			e := u16((r + 1) * (N + 1) + col + 1)
			mesh.indices[ii] = a;mesh.indices[ii + 1] = d;mesh.indices[ii + 2] = b;ii += 3
			mesh.indices[ii] = b;mesh.indices[ii + 1] = d;mesh.indices[ii + 2] = e;ii += 3
		}
	}
	rl.UploadMesh(&mesh, false)
	ch.terr = mesh

	ch.water, ch.has_water = build_water(w, co)
	cxw := ox + f32(CHUNK) * 0.5
	czw := oz + f32(CHUNK) * 0.5
	ch.center = {cxw, sim.terrain_height(w, cxw, czw), czw}
	ch.radius = 40
	return ch
}

// Water surface DERIVED FROM THE FLUID SIM: per grid point, sample the fluid's
// surface height + depth; emit a quad over any cell that has water, with per-corner
// height (so lakes are flat, rivers descend). Dry corners sit on the terrain with
// depth<0 so the shader discards them -> clean water/land edges.
build_water :: proc(w: ^sim.World, co: [2]int) -> (mesh: rl.Mesh, has_water: bool) {
	wn := CHUNK / WATER_STEP + 1
	ox := f32(co.x * CHUNK)
	oz := f32(co.y * CHUNK)

	surf := make([]f32, wn * wn)     // water surface (or terrain if dry)
	dep := make([]f32, wn * wn)      // water depth (<0 dry)
	flow := make([][2]f32, wn * wn)  // fluid flow velocity (baked into normals)
	defer delete(surf)
	defer delete(dep)
	defer delete(flow)
	for r in 0 ..< wn {
		for col in 0 ..< wn {
			x := ox + f32(col * WATER_STEP)
			z := oz + f32(r * WATER_STEP)
			s, has := sim.fluid_surface(w, x, z)
			t := sim.terrain_height(w, x, z)
			if has {
				dd := s - t // fine water column, for the geometry feather
				// feather the shoreline: the shallow rim eases down onto the terrain
				// so edges taper instead of standing up as little walls/spikes
				fac := clamp(dd / 0.6, 0, 1)
				surf[r * wn + col] = t + dd * fac
				// SMOOTH depth (surface - smoothed bed) for shading, so the depth
				// gradient is clean (no per-cell noise -> no diamond panes)
				dep[r * wn + col] = max(s - sim.fluid_bed(w, x, z), 0.04)
				flow[r * wn + col] = sim.fluid_velocity(w, x, z)
			} else {
				surf[r * wn + col] = t
				dep[r * wn + col] = -1
				flow[r * wn + col] = {0, 0}
			}
		}
	}

	pos: [dynamic]f32
	dp: [dynamic]f32
	nrm: [dynamic]f32 // flow baked as (vx, 0, vz)
	defer delete(pos)
	defer delete(dp)
	defer delete(nrm)
	push :: proc(pos, dp, nrm: ^[dynamic]f32, x, y, z, d, fx, fz: f32) {
		append(pos, x, y, z)
		append(dp, d)
		append(nrm, fx, 0, fz)
	}
	for r in 0 ..< wn - 1 {
		for col in 0 ..< wn - 1 {
			i00 := r * wn + col
			i01 := r * wn + col + 1
			i10 := (r + 1) * wn + col
			i11 := (r + 1) * wn + col + 1
			if !(dep[i00] > 0 || dep[i01] > 0 || dep[i10] > 0 || dep[i11] > 0) do continue
			has_water = true
			x0 := ox + f32(col * WATER_STEP)
			x1 := x0 + f32(WATER_STEP)
			z0 := oz + f32(r * WATER_STEP)
			z1 := z0 + f32(WATER_STEP)
			push(&pos, &dp, &nrm, x0, surf[i00], z0, dep[i00], flow[i00].x, flow[i00].y)
			push(&pos, &dp, &nrm, x0, surf[i10], z1, dep[i10], flow[i10].x, flow[i10].y)
			push(&pos, &dp, &nrm, x1, surf[i01], z0, dep[i01], flow[i01].x, flow[i01].y)
			push(&pos, &dp, &nrm, x1, surf[i01], z0, dep[i01], flow[i01].x, flow[i01].y)
			push(&pos, &dp, &nrm, x0, surf[i10], z1, dep[i10], flow[i10].x, flow[i10].y)
			push(&pos, &dp, &nrm, x1, surf[i11], z1, dep[i11], flow[i11].x, flow[i11].y)
		}
	}
	if !has_water do return
	n := len(pos) / 3
	mesh.vertexCount = c.int(n)
	mesh.triangleCount = c.int(n / 3)
	mesh.vertices = cast([^]f32)rl.MemAlloc(c.uint(len(pos) * size_of(f32)))
	mesh.texcoords = cast([^]f32)rl.MemAlloc(c.uint(n * 2 * size_of(f32)))
	mesh.normals = cast([^]f32)rl.MemAlloc(c.uint(len(nrm) * size_of(f32)))
	for i in 0 ..< len(pos) do mesh.vertices[i] = pos[i]
	for i in 0 ..< len(nrm) do mesh.normals[i] = nrm[i]
	for i in 0 ..< n {mesh.texcoords[i * 2] = dp[i];mesh.texcoords[i * 2 + 1] = 0}
	rl.UploadMesh(&mesh, false)
	return
}

R_WATER       :: 6 // rebuild water meshes within this radius of the camera
WATER_REFRESH :: 8 // ...staggered, once every this many frames per chunk

// Rebuild nearby chunks' water meshes from the (changing) fluid state, staggered
// so only a few rebuild each frame.
chunks_refresh_water :: proc(c: ^Chunks, w: ^sim.World, cam: rl.Vector3, frame: int) {
	pc := chunk_of(cam.x, cam.z)
	todo: [dynamic][2]int
	defer delete(todo)
	for co, _ in c.m {
		if abs(co.x - pc.x) > R_WATER || abs(co.y - pc.y) > R_WATER do continue
		hsh := abs((co.x * 73856093) ~ (co.y * 19349663))
		if (frame + hsh) % WATER_REFRESH == 0 do append(&todo, co)
	}
	for co in todo {
		ch := c.m[co]
		if ch.has_water do rl.UnloadMesh(ch.water)
		ch.water, ch.has_water = build_water(w, co)
		c.m[co] = ch
	}
}
