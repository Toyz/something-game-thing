package main

// Rivers — real downhill-traced watercourses that carve channels into the terrain.
//
// Like the cave worms, the world is split into regions; each region deterministically
// spawns a couple of river SOURCES at high ground and traces a path DOWNHILL (following
// the terrain gradient, with momentum) until it reaches the sea. Each step lays a
// segment whose width grows toward the mouth. A point's `river_carve` is the channel
// depth from the nearest segment (parabolic cross-section), subtracted from the base
// terrain by `height_at` so the world actually has river valleys.
//
// Tracing uses `base_height_at` (the UNCARVED terrain) so it never recurses through the
// carve, and a per-region spatial grid keeps `river_carve` cheap on the height_at hot path.

import "core:math"
import "core:sync"
import rl "vendor:raylib"

import "engine"

RIVER_REGION    :: f32(380.0) // region size in XZ (rivers are large features)
RIVERS_PER_REG  :: 3
RIVER_STEP      :: f32(9.0)  // segment length
RIVER_MAX_STEPS :: 130       // longest river
RIVER_REACH     :: 2         // regions a river can wander into
RIVER_CELL      :: f32(24.0) // spatial-grid cell size
RIVER_W0        :: f32(2.6)  // half-width at the source
RIVER_WMAX      :: f32(10.0) // half-width near the mouth
RIVER_DEPTH     :: f32(3.4)  // max channel carve depth
RIVER_SRC_MIN_H :: f32(16.0) // sources must be at least this high
RIVER_FILL_R    :: f32(0.6)  // water surface sits this far below the terrain reference

River_Seg :: struct {
	a, b:   rl.Vector2, // XZ endpoints
	wa, wb: f32,        // half-widths at a, b
	ya, yb: f32,        // water-surface height at a, b — MONOTONICALLY descending
}

@(private = "file")
River_Region :: struct {
	segs:    [dynamic]River_Seg,
	lo:      [2]f32,
	gw:      int,
	buckets: [][dynamic]int,
}

@(private = "file")
river_cache: map[[2]int]River_Region

// river_carve is queried by height_at from both threads; this guards the lazily
// built region cache (uncontended almost always).
@(private = "file")
river_mu: sync.Mutex

river_region_of :: proc(x, z: f32) -> [2]int {
	return {int(math.floor(x / RIVER_REGION)), int(math.floor(z / RIVER_REGION))}
}

// Low-passed terrain height for tracing: averages out the fine fBm bumps so a
// river follows the large-scale slope instead of getting trapped in tiny pits.
@(private = "file")
trace_h :: proc(x, z: f32, seed: i64) -> f32 {
	r :: f32(15.0)
	s := base_height_at(x, z, seed) * 2
	s += base_height_at(x + r, z, seed) + base_height_at(x - r, z, seed)
	s += base_height_at(x, z + r, seed) + base_height_at(x, z - r, seed)
	return s / 6
}

// Downhill unit direction on the smoothed terrain.
@(private = "file")
downhill :: proc(x, z: f32, seed: i64) -> rl.Vector2 {
	e :: f32(6.0)
	gx := trace_h(x + e, z, seed) - trace_h(x - e, z, seed)
	gz := trace_h(x, z + e, seed) - trace_h(x, z - e, seed)
	g := rl.Vector2{-gx, -gz}
	if rl.Vector2Length(g) < 1e-4 do return {0, 0}
	return rl.Vector2Normalize(g)
}

@(private = "file")
rot2 :: proc(v: rl.Vector2, a: f32) -> rl.Vector2 {
	c := math.cos(a)
	s := math.sin(a)
	return {v.x * c - v.y * s, v.x * s + v.y * c}
}

@(private = "file")
gen_region_rivers :: proc(rx, rz: int, seed: i64, out: ^[dynamic]River_Seg) {
	r: engine.Rng
	r.state =
		u64(seed) ~
		(u64(u32(rx)) * 0x9E3779B97F4A7C15) ~
		(u64(u32(rz)) * 0xD1B54A32D192ED03) ~
		0x12345678ABCDEF01
	if r.state == 0 do r.state = 1

	ox := f32(rx) * RIVER_REGION
	oz := f32(rz) * RIVER_REGION
	for _ in 0 ..< RIVERS_PER_REG {
		// pick the highest of several sampled spots as the spring
		src := rl.Vector2{}
		best_h := f32(-1e9)
		for _ in 0 ..< 14 {
			sx := ox + engine.rng_f32(&r) * RIVER_REGION
			sz := oz + engine.rng_f32(&r) * RIVER_REGION
			h := base_height_at(sx, sz, seed)
			if h > best_h {best_h = h; src = {sx, sz}}
		}
		if best_h < RIVER_SRC_MIN_H do continue // nowhere high enough -> no river

		pos := src
		dir := downhill(pos.x, pos.y, seed)
		if dir == (rl.Vector2{}) do continue
		level := base_height_at(pos.x, pos.y, seed) // water surface = running min of the ACTUAL terrain
		for step in 0 ..< RIVER_MAX_STEPS {
			bh := trace_h(pos.x, pos.y, seed)
			if bh < WATER_LEVEL + 0.5 do break // reached the sea

			// steepest-descent search over a forward arc: follow the valley instead
			// of veering off and stalling on a slope
			best_dir := dir
			best_drop := f32(-1e30)
			for a in -3 ..= 3 {
				cd := rot2(dir, f32(a) * 0.26)
				cp := pos + cd * RIVER_STEP
				drop := bh - trace_h(cp.x, cp.y, seed) // >0 descending
				if drop > best_drop {best_drop = drop; best_dir = cd}
			}
			if best_drop < -1.0 do break // even the steepest way is uphill -> basin/pit

			dir = rl.Vector2Normalize(dir * 0.35 + best_dir * 0.65)
			next := pos + dir * RIVER_STEP

			// water surface only ever DESCENDS (never flows uphill); it flattens
			// into a pool where the terrain briefly rises.
			ya := level - RIVER_FILL_R
			level = min(level, base_height_at(next.x, next.y, seed))
			yb := level - RIVER_FILL_R

			t0 := f32(step) / f32(RIVER_MAX_STEPS)
			t1 := f32(step + 1) / f32(RIVER_MAX_STEPS)
			append(
				out,
				River_Seg {
					pos,
					next,
					math.lerp(RIVER_W0, RIVER_WMAX, t0),
					math.lerp(RIVER_W0, RIVER_WMAX, t1),
					ya,
					yb,
				},
			)
			pos = next
		}
	}
}

@(private = "file")
seg_overlaps_region :: proc(s: River_Seg, rx, rz: int) -> bool {
	lo_x := f32(rx) * RIVER_REGION
	lo_z := f32(rz) * RIVER_REGION
	m := max(s.wa, s.wb) + 1
	minx := min(s.a.x, s.b.x) - m
	maxx := max(s.a.x, s.b.x) + m
	minz := min(s.a.y, s.b.y) - m
	maxz := max(s.a.y, s.b.y) + m
	return maxx >= lo_x && minx <= lo_x + RIVER_REGION && maxz >= lo_z && minz <= lo_z + RIVER_REGION
}

@(private = "file")
river_region_data :: proc(rx, rz: int, seed: i64) -> ^River_Region {
	key := [2]int{rx, rz}
	if reg, ok := &river_cache[key]; ok do return reg

	reg: River_Region
	reg.lo = {f32(rx) * RIVER_REGION, f32(rz) * RIVER_REGION}
	reg.gw = int(math.ceil(RIVER_REGION / RIVER_CELL))
	reg.buckets = make([][dynamic]int, reg.gw * reg.gw)

	scratch: [dynamic]River_Seg
	for dz in -RIVER_REACH ..= RIVER_REACH {
		for dx in -RIVER_REACH ..= RIVER_REACH {
			clear(&scratch)
			gen_region_rivers(rx + dx, rz + dz, seed, &scratch)
			for s in scratch {
				if seg_overlaps_region(s, rx, rz) do append(&reg.segs, s)
			}
		}
	}
	delete(scratch)

	for s, si in reg.segs {
		m := max(s.wa, s.wb)
		minx := min(s.a.x, s.b.x) - m
		maxx := max(s.a.x, s.b.x) + m
		minz := min(s.a.y, s.b.y) - m
		maxz := max(s.a.y, s.b.y) + m
		cx0 := clamp(int((minx - reg.lo.x) / RIVER_CELL), 0, reg.gw - 1)
		cx1 := clamp(int((maxx - reg.lo.x) / RIVER_CELL), 0, reg.gw - 1)
		cz0 := clamp(int((minz - reg.lo.y) / RIVER_CELL), 0, reg.gw - 1)
		cz1 := clamp(int((maxz - reg.lo.y) / RIVER_CELL), 0, reg.gw - 1)
		if maxx < reg.lo.x || minx > reg.lo.x + RIVER_REGION do continue
		if maxz < reg.lo.y || minz > reg.lo.y + RIVER_REGION do continue
		for cz in cz0 ..= cz1 {
			for cx in cx0 ..= cx1 {
				append(&reg.buckets[cz * reg.gw + cx], si)
			}
		}
	}

	river_cache[key] = reg
	return &river_cache[key]
}

@(private = "file")
point_seg :: proc(p, a, b: rl.Vector2) -> (dist: f32, t: f32) {
	ab := b - a
	denom := rl.Vector2DotProduct(ab, ab)
	tt := denom > 0 ? clamp(rl.Vector2DotProduct(p - a, ab) / denom, 0, 1) : 0
	closest := a + ab * tt
	return rl.Vector2Length(p - closest), tt
}

// Channel depth to subtract from the base terrain at (x,z): a smooth parabolic
// cross-section from the nearest river segment (0 outside any channel).
river_carve :: proc(x, z: f32, seed: i64) -> f32 {
	sync.mutex_lock(&river_mu)
	defer sync.mutex_unlock(&river_mu)
	rc := river_region_of(x, z)
	reg := river_region_data(rc.x, rc.y, seed)
	cx := clamp(int((x - reg.lo.x) / RIVER_CELL), 0, reg.gw - 1)
	cz := clamp(int((z - reg.lo.y) / RIVER_CELL), 0, reg.gw - 1)
	p := rl.Vector2{x, z}
	carve := f32(0)
	for si in reg.buckets[cz * reg.gw + cx] {
		s := reg.segs[si]
		d, t := point_seg(p, s.a, s.b)
		w := s.wa + (s.wb - s.wa) * t
		if d < w {
			u := d / w
			c := RIVER_DEPTH * (1 - u * u) // parabolic bed
			if c > carve do carve = c
		}
	}
	return carve
}

// Diagnostic: max base height, total unique segments across the region, and the
// location of the river channel nearest to the origin (for a camera to look at).
river_debug :: proc(seed: i64) -> (maxh: f32, nseg: int, near: rl.Vector2, found: bool) {
	for gx := -500; gx <= 500; gx += 8 {
		for gz := -500; gz <= 500; gz += 8 {
			h := base_height_at(f32(gx), f32(gz), seed)
			if h > maxh do maxh = h
		}
	}
	sync.mutex_lock(&river_mu)
	reg := river_region_data(0, 0, seed)
	nseg = len(reg.segs)
	sync.mutex_unlock(&river_mu)

	best := f32(1e30)
	for gx := -600; gx <= 600; gx += 5 {
		for gz := -600; gz <= 600; gz += 5 {
			if river_carve(f32(gx), f32(gz), seed) > 2.5 {
				d := f32(gx) * f32(gx) + f32(gz) * f32(gz)
				if d < best {best = d; near = {f32(gx), f32(gz)}; found = true}
			}
		}
	}
	return
}

// Scan outward for the river channel nearest the origin (for the river showcase camera).
find_nearest_river :: proc(seed: i64, max_r: f32) -> (near: rl.Vector2, found: bool) {
	best := f32(1e30)
	m := int(max_r)
	for gx := -m; gx <= m; gx += 5 {
		for gz := -m; gz <= m; gz += 5 {
			if river_carve(f32(gx), f32(gz), seed) > 2.5 {
				d := f32(gx * gx + gz * gz)
				if d < best {best = d; near = {f32(gx), f32(gz)}; found = true}
			}
		}
	}
	return
}

// The river WATER SURFACE height at (x,z) and whether (x,z) is inside a channel,
// taken from the nearest segment's monotonic surface + downstream flow direction.
// Used to lay the flowing river water.
river_surf :: proc(x, z: f32, seed: i64) -> (surf_y: f32, flow: rl.Vector2, in_channel: bool) {
	sync.mutex_lock(&river_mu)
	defer sync.mutex_unlock(&river_mu)
	rc := river_region_of(x, z)
	reg := river_region_data(rc.x, rc.y, seed)
	cx := clamp(int((x - reg.lo.x) / RIVER_CELL), 0, reg.gw - 1)
	cz := clamp(int((z - reg.lo.y) / RIVER_CELL), 0, reg.gw - 1)
	p := rl.Vector2{x, z}
	best_d := f32(1e30)
	for si in reg.buckets[cz * reg.gw + cx] {
		s := reg.segs[si]
		d, t := point_seg(p, s.a, s.b)
		w := s.wa + (s.wb - s.wa) * t
		if d < w && d < best_d {
			best_d = d
			surf_y = s.ya + (s.yb - s.ya) * t
			fl := s.b - s.a
			flow = rl.Vector2Length(fl) > 1e-5 ? rl.Vector2Normalize(fl) : rl.Vector2{0, 0}
			in_channel = true
		}
	}
	return
}
