package main

// Volumetric terrain via a 3D density field + Naive Surface Nets.
//
// density(x,y,z) > 0 is solid rock/ground, < 0 is air; the terrain surface is
// the isosurface density == 0. Because it's a full 3D field (not a heightmap) it
// can have overhangs and, crucially, CAVES — carved by subtracting tunnel +
// cavern noise underground, which also opens the occasional entrance where a
// cave reaches the surface.
//
// Surface Nets: one vertex per cell that straddles the surface (placed at the
// average of its edge crossings, with a gradient normal); quads connect the
// cell-vertices around every grid edge that flips sign. Smooth, watertight, and
// far simpler than marching-cubes' 256-entry tables.

import "core:c"
import "core:math"
import rl "vendor:raylib"

VOXEL      :: f32(2.0)  // isosurface voxel size (world units)
CAVE_DEPTH :: f32(54.0) // how far below the surface the meshed volume extends (past bedrock)
BEDROCK    :: f32(50.0) // solid below this depth — caps cave bottoms

smoothstep :: proc(e0, e1, x: f32) -> f32 {
	t := clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
}

// Signed density: >0 solid, <0 air, surface at 0. Caves are carved by the worm
// network (worms.odin): a point inside any tunnel capsule becomes air, as a
// signed distance so the walls are smooth.
CAVES_ON :: true

density :: proc(x, y, z: f32, seed: i64) -> f32 {
	surf := height_at(x, z, seed) - y // >0 below the surface (solid)
	when !CAVES_ON do return surf
	if surf <= 0 do return surf        // above ground -> air
	if surf > BEDROCK do return surf   // bedrock -> solid, caps cave bottoms

	carve := worm_carve(x, y, z, seed) // >0 == inside a tunnel (signed distance)
	return min(surf, -carve)           // inside a tunnel -> air; else solid
}

// True when a cave has eaten the ground at or just under the heightmap surface
// here — so a prop or grass blade placed at height_at would hang in the air over
// the opening. Scans a band below the nominal surface for any void.
surface_open :: proc(wx, wz, h: f32, seed: i64) -> bool {
	for d := f32(0.3); d <= 7.0; d += 0.6 {
		if density(wx, h - d, wz, seed) < 0 do return true
	}
	return false
}

// Sky-light: how exposed a surface point is to the open sky above (1 = open
// ground, ~0 = deep underground). A short upward march through the density —
// each solid layer overhead darkens it. Baked per vertex, used by the lighting
// shader to make caves dark (lit only by the lantern).
sky_light :: proc(p: rl.Vector3, seed: i64) -> f32 {
	s := f32(1)
	for k in 1 ..= 8 {
		if density(p.x, p.y + f32(k) * 2.5, p.z, seed) > 0 do s *= 0.6
	}
	return s
}

// Outward surface normal = -normalize(gradient of density) (density rises into
// solid, so its gradient points inward).
density_normal :: proc(x, y, z: f32, seed: i64) -> rl.Vector3 {
	e :: f32(0.75)
	gx := density(x + e, y, z, seed) - density(x - e, y, z, seed)
	gy := density(x, y + e, z, seed) - density(x, y - e, z, seed)
	gz := density(x, y, z + e, seed) - density(x, y, z - e, seed)
	return rl.Vector3Normalize({-gx, -gy, -gz})
}

// Colour a surface-nets vertex: terrain bands up top, darker rock/dirt for cave
// walls (well below the local surface).
mc_color :: proc(pos, n: rl.Vector3, seed: i64) -> rl.Color {
	surf_h := height_at(pos.x, pos.z, seed)
	if pos.y < surf_h - 2.5 {
		// underground -> cave rock, shaded a touch by depth
		t := clamp((surf_h - pos.y) / 40.0, 0, 1)
		base := u8(96 - int(30 * t))
		return {base, u8(f32(base) * 0.9), u8(f32(base) * 0.8), 255}
	}
	return terrain_color(pos.y, 1 - n.y)
}

// The 8 cube-corner offsets and the 12 edges (pairs of corner indices).
@(private = "file")
CORNER := [8][3]int{{0, 0, 0}, {1, 0, 0}, {1, 0, 1}, {0, 0, 1}, {0, 1, 0}, {1, 1, 0}, {1, 1, 1}, {0, 1, 1}}
@(private = "file")
EDGE := [12][2]int {
	{0, 1}, {1, 2}, {2, 3}, {3, 0}, // bottom
	{4, 5}, {5, 6}, {6, 7}, {7, 4}, // top
	{0, 4}, {1, 5}, {2, 6}, {3, 7}, // verticals
}

// Build a chunk's terrain+cave mesh with Naive Surface Nets over its 3D density.
// Horizontal cells overlap the neighbouring chunk by one so boundaries stitch
// (no seams). Chunks are 2D columns, so overlap is X/Z only.
build_chunk_mesh :: proc(cx, cz: int, seed: i64) -> rl.Mesh {
	base := CHUNK_SIZE / int(VOXEL) // base cells per side
	hc := base + 1                  // horizontal cells incl. 1 overlap cell
	hp := hc + 1                    // horizontal grid points per side
	ox := f32(cx * CHUNK_SIZE) * CELL_SIZE
	oz := f32(cz * CHUNK_SIZE) * CELL_SIZE

	// vertical band around the surface (deep enough for caves when enabled)
	smin, smax := f32(1e9), f32(-1e9)
	for iz in 0 ..< hp {
		for ix in 0 ..< hp {
			h := height_at(ox + f32(ix) * VOXEL, oz + f32(iz) * VOXEL, seed)
			smin = min(smin, h)
			smax = max(smax, h)
		}
	}
	band := CAVES_ON ? CAVE_DEPTH : VOXEL * 2
	// snap ymin to a global multiple of VOXEL so neighbouring chunks share the
	// same 3D grid in Y (otherwise their boundary vertices differ -> a seam)
	ymin := math.floor((smin - band) / VOXEL) * VOXEL
	ymax := math.ceil(smax + VOXEL)
	ny := int((ymax - ymin) / VOXEL) + 1 // cells in Y

	// sample density at every grid point (hp x hp x (ny+1))
	dens := make([]f32, hp * hp * (ny + 1))
	defer delete(dens)
	didx :: proc(ix, iy, iz, hp: int) -> int {return (iy * hp + iz) * hp + ix}
	for iy in 0 ..= ny {
		wy := ymin + f32(iy) * VOXEL
		for iz in 0 ..< hp {
			wz := oz + f32(iz) * VOXEL
			for ix in 0 ..< hp {
				dens[didx(ix, iy, iz, hp)] = density(ox + f32(ix) * VOXEL, wy, wz, seed)
			}
		}
	}

	// one vertex per surface-straddling cell (hc x hc x ny cells)
	ncell := hc * hc * ny
	cell_v := make([]int, ncell)
	cell_pos := make([]rl.Vector3, ncell)
	cell_norm := make([]rl.Vector3, ncell)
	cell_col := make([]rl.Color, ncell)
	cell_sky := make([]f32, ncell)
	defer delete(cell_v)
	defer delete(cell_pos)
	defer delete(cell_norm)
	defer delete(cell_col)
	defer delete(cell_sky)
	for i in 0 ..< ncell do cell_v[i] = -1
	cidx :: proc(ix, iy, iz, hc: int) -> int {return (iy * hc + iz) * hc + ix}

	pos: [dynamic]f32
	nrm: [dynamic]f32
	col: [dynamic]u8
	tex: [dynamic]f32 // sky-light per vertex (texcoord.x)
	defer delete(pos)
	defer delete(nrm)
	defer delete(col)
	defer delete(tex)
	nverts := 0

	for iy in 0 ..< ny {
		for iz in 0 ..< hc {
			for ix in 0 ..< hc {
				d: [8]f32
				solid := 0
				for c in 0 ..< 8 {
					d[c] = dens[didx(ix + CORNER[c][0], iy + CORNER[c][1], iz + CORNER[c][2], hp)]
					if d[c] > 0 do solid += 1
				}
				if solid == 0 || solid == 8 do continue // no crossing

				sum := rl.Vector3{}
				cnt := 0
				for e in 0 ..< 12 {
					a := EDGE[e][0]
					b := EDGE[e][1]
					if (d[a] > 0) == (d[b] > 0) do continue
					t := d[a] / (d[a] - d[b])
					ca := CORNER[a]
					cb := CORNER[b]
					sum += {
						f32(ca[0]) + t * f32(cb[0] - ca[0]),
						f32(ca[1]) + t * f32(cb[1] - ca[1]),
						f32(ca[2]) + t * f32(cb[2] - ca[2]),
					}
					cnt += 1
				}
				local := sum * (1.0 / f32(cnt))
				wp := rl.Vector3 {
					ox + (f32(ix) + local.x) * VOXEL,
					ymin + (f32(iy) + local.y) * VOXEL,
					oz + (f32(iz) + local.z) * VOXEL,
				}
				vn := density_normal(wp.x, wp.y, wp.z, seed)
				ci := cidx(ix, iy, iz, hc)
				cell_v[ci] = nverts
				cell_pos[ci] = wp
				cell_norm[ci] = vn
				cell_col[ci] = mc_color(wp, vn, seed)
				cell_sky[ci] = sky_light(wp, seed)
				nverts += 1
			}
		}
	}

	push :: proc(pos, nrm, tex: ^[dynamic]f32, col: ^[dynamic]u8, p, vn: rl.Vector3, c: rl.Color, s: f32) {
		append(pos, p.x, p.y, p.z)
		append(nrm, vn.x, vn.y, vn.z)
		append(col, c[0], c[1], c[2], c[3])
		append(tex, s, 0)
	}
	quad :: proc(
		pos, nrm, tex: ^[dynamic]f32, col: ^[dynamic]u8,
		cell_v: []int, cell_pos, cell_norm: []rl.Vector3, cell_col: []rl.Color, cell_sky: []f32,
		a, b, c2, d2: int, flip: bool,
	) {
		if cell_v[a] < 0 || cell_v[b] < 0 || cell_v[c2] < 0 || cell_v[d2] < 0 do return
		i0, i1, i2, i3 := a, b, c2, d2
		if flip do i0, i1, i2, i3 = a, d2, c2, b
		push(pos, nrm, tex, col, cell_pos[i0], cell_norm[i0], cell_col[i0], cell_sky[i0])
		push(pos, nrm, tex, col, cell_pos[i1], cell_norm[i1], cell_col[i1], cell_sky[i1])
		push(pos, nrm, tex, col, cell_pos[i2], cell_norm[i2], cell_col[i2], cell_sky[i2])
		push(pos, nrm, tex, col, cell_pos[i0], cell_norm[i0], cell_col[i0], cell_sky[i0])
		push(pos, nrm, tex, col, cell_pos[i2], cell_norm[i2], cell_col[i2], cell_sky[i2])
		push(pos, nrm, tex, col, cell_pos[i3], cell_norm[i3], cell_col[i3], cell_sky[i3])
	}

	// For every grid edge that flips sign, connect the 4 cells around it.
	for iy in 0 ..= ny {
		for iz in 0 ..< hp {
			for ix in 0 ..< hp {
				d0 := dens[didx(ix, iy, iz, hp)]
				s0 := d0 > 0
				// X edge -> the 4 surrounding cells vary in Y,Z (all must be in range)
				if ix < hc && iy > 0 && iy < ny && iz > 0 && iz < hc {
					if s0 != (dens[didx(ix + 1, iy, iz, hp)] > 0) {
						quad(
							&pos, &nrm, &tex, &col, cell_v[:], cell_pos[:], cell_norm[:], cell_col[:], cell_sky[:],
							cidx(ix, iy - 1, iz - 1, hc), cidx(ix, iy, iz - 1, hc),
							cidx(ix, iy, iz, hc), cidx(ix, iy - 1, iz, hc),
							!s0,
						)
					}
				}
				// Y edge -> cells vary in X,Z
				if iy < ny && ix > 0 && ix < hc && iz > 0 && iz < hc {
					if s0 != (dens[didx(ix, iy + 1, iz, hp)] > 0) {
						quad(
							&pos, &nrm, &tex, &col, cell_v[:], cell_pos[:], cell_norm[:], cell_col[:], cell_sky[:],
							cidx(ix - 1, iy, iz - 1, hc), cidx(ix, iy, iz - 1, hc),
							cidx(ix, iy, iz, hc), cidx(ix - 1, iy, iz, hc),
							s0,
						)
					}
				}
				// Z edge -> cells vary in X,Y
				if iz < hc && ix > 0 && ix < hc && iy > 0 && iy < ny {
					if s0 != (dens[didx(ix, iy, iz + 1, hp)] > 0) {
						quad(
							&pos, &nrm, &tex, &col, cell_v[:], cell_pos[:], cell_norm[:], cell_col[:], cell_sky[:],
							cidx(ix - 1, iy - 1, iz, hc), cidx(ix, iy - 1, iz, hc),
							cidx(ix, iy, iz, hc), cidx(ix - 1, iy, iz, hc),
							!s0,
						)
					}
				}
			}
		}
	}

	vcount := len(pos) / 3
	mesh: rl.Mesh
	mesh.vertexCount = c.int(vcount)
	mesh.triangleCount = c.int(vcount / 3)
	if vcount == 0 do return mesh
	mesh.vertices = cast([^]f32)rl.MemAlloc(c.uint(len(pos) * size_of(f32)))
	mesh.normals = cast([^]f32)rl.MemAlloc(c.uint(len(nrm) * size_of(f32)))
	mesh.colors = cast([^]u8)rl.MemAlloc(c.uint(len(col) * size_of(u8)))
	mesh.texcoords = cast([^]f32)rl.MemAlloc(c.uint(len(tex) * size_of(f32))) // .x = sky-light
	for i in 0 ..< len(pos) do mesh.vertices[i] = pos[i]
	for i in 0 ..< len(nrm) do mesh.normals[i] = nrm[i]
	for i in 0 ..< len(col) do mesh.colors[i] = col[i]
	for i in 0 ..< len(tex) do mesh.texcoords[i] = tex[i]
	// NB: not uploaded here — this runs on the chunk-builder worker thread. The
	// main thread calls rl.UploadMesh (the only GL-touching step) after handoff.
	return mesh
}
