package engine

// Generic CPU-side mesh construction: accumulate flat-shaded triangles with
// per-vertex colours, then upload as a raylib Mesh. Domain-agnostic — the game
// uses it to build trees, rocks, grass blades, etc.

import "core:c"
import "core:math"
import rl "vendor:raylib"

Mesh_Builder :: struct {
	pos:  [dynamic]f32,
	norm: [dynamic]f32,
	col:  [dynamic]u8,
}

mb_destroy :: proc(mb: ^Mesh_Builder) {
	delete(mb.pos)
	delete(mb.norm)
	delete(mb.col)
}

// Emit a triangle, auto-orienting winding + normal to face away from `center`
// (correct for convex shapes), so nothing is back-face culled.
mb_tri :: proc(mb: ^Mesh_Builder, a, b, cc: rl.Vector3, color: rl.Color, center: rl.Vector3) {
	tri_center := (a + b + cc) * (1.0 / 3.0)
	outward := rl.Vector3Normalize(tri_center - center)
	v0, v1, v2 := a, b, cc
	n := rl.Vector3Normalize(rl.Vector3CrossProduct(v1 - v0, v2 - v0))
	if rl.Vector3DotProduct(n, outward) < 0 {
		v1, v2 = v2, v1
		n = -n
	}
	verts := [3]rl.Vector3{v0, v1, v2}
	for v in verts {
		append(&mb.pos, v.x, v.y, v.z)
		append(&mb.norm, n.x, n.y, n.z)
		append(&mb.col, color[0], color[1], color[2], color[3])
	}
}

// Push a single vertex with an explicit normal + colour (for flat up-normals /
// per-vertex colour gradients, e.g. grass blades).
mb_vert :: proc(mb: ^Mesh_Builder, p, n: rl.Vector3, color: rl.Color) {
	append(&mb.pos, p.x, p.y, p.z)
	append(&mb.norm, n.x, n.y, n.z)
	append(&mb.col, color[0], color[1], color[2], color[3])
}

mb_quad :: proc(mb: ^Mesh_Builder, a, b, cc, d: rl.Vector3, color: rl.Color, center: rl.Vector3) {
	mb_tri(mb, a, b, cc, color, center)
	mb_tri(mb, a, cc, d, color, center)
}

mb_box :: proc(mb: ^Mesh_Builder, mn, mx: rl.Vector3, color: rl.Color) {
	c := (mn + mx) * 0.5
	p000 := rl.Vector3{mn.x, mn.y, mn.z}
	p100 := rl.Vector3{mx.x, mn.y, mn.z}
	p110 := rl.Vector3{mx.x, mx.y, mn.z}
	p010 := rl.Vector3{mn.x, mx.y, mn.z}
	p001 := rl.Vector3{mn.x, mn.y, mx.z}
	p101 := rl.Vector3{mx.x, mn.y, mx.z}
	p111 := rl.Vector3{mx.x, mx.y, mx.z}
	p011 := rl.Vector3{mn.x, mx.y, mx.z}
	mb_quad(mb, p000, p100, p110, p010, color, c)
	mb_quad(mb, p001, p101, p111, p011, color, c)
	mb_quad(mb, p000, p010, p011, p001, color, c)
	mb_quad(mb, p100, p110, p111, p101, color, c)
	mb_quad(mb, p000, p100, p101, p001, color, c)
	mb_quad(mb, p010, p110, p111, p011, color, c)
}

mb_cone :: proc(mb: ^Mesh_Builder, base: rl.Vector3, radius, height: f32, sides: int, color: rl.Color) {
	center := base + rl.Vector3{0, height * 0.5, 0}
	apex := base + rl.Vector3{0, height, 0}
	for i in 0 ..< sides {
		a0 := f32(i) / f32(sides) * math.TAU
		a1 := f32(i + 1) / f32(sides) * math.TAU
		p0 := base + rl.Vector3{math.cos(a0) * radius, 0, math.sin(a0) * radius}
		p1 := base + rl.Vector3{math.cos(a1) * radius, 0, math.sin(a1) * radius}
		mb_tri(mb, apex, p0, p1, color, center) // side
		mb_tri(mb, base, p0, p1, color, center) // base cap
	}
}

mb_to_mesh :: proc(mb: ^Mesh_Builder) -> rl.Mesh {
	vcount := len(mb.pos) / 3
	mesh: rl.Mesh
	mesh.vertexCount = c.int(vcount)
	mesh.triangleCount = c.int(vcount / 3)
	mesh.vertices = cast([^]f32)rl.MemAlloc(c.uint(len(mb.pos) * size_of(f32)))
	mesh.normals = cast([^]f32)rl.MemAlloc(c.uint(len(mb.norm) * size_of(f32)))
	mesh.colors = cast([^]u8)rl.MemAlloc(c.uint(len(mb.col) * size_of(u8)))
	// texcoord.x carries a "sky-light" factor used by the lighting shader; props
	// are fully sky-lit (1). (The terrain mesher bakes real sky occlusion here.)
	mesh.texcoords = cast([^]f32)rl.MemAlloc(c.uint(vcount * 2 * size_of(f32)))
	for i in 0 ..< len(mb.pos) do mesh.vertices[i] = mb.pos[i]
	for i in 0 ..< len(mb.norm) do mesh.normals[i] = mb.norm[i]
	for i in 0 ..< len(mb.col) do mesh.colors[i] = mb.col[i]
	for i in 0 ..< vcount {
		mesh.texcoords[i * 2 + 0] = 1
		mesh.texcoords[i * 2 + 1] = 0
	}
	rl.UploadMesh(&mesh, false)
	return mesh
}
