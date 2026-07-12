package main

// Worm cave carver — the real thing, not noise thresholds.
//
// The world is divided into regions. Each region deterministically spawns a few
// cave "worms": a worm starts underground and traces a smoothly-wandering path,
// laying down a chain of capsule segments of controlled radius (so every tunnel
// is walkable, and radius bumps make rooms). Because a worm can wander into
// neighbouring regions, a region's queryable segment list is the union of all
// worms (from itself + neighbours) whose capsules overlap it — generated once
// and cached.
//
// density() then carves air wherever a point is inside any capsule, as a signed
// distance (radius - distance), so tunnels have smooth walls and the SAME caves
// are seen by the mesher, the player's collision and the cave-darkness bake.

import "core:math"
import "core:sync"
import rl "vendor:raylib"

import "engine"

WORM_REGION      :: f32(150.0) // region size in XZ
WORMS_PER_REGION :: 4
WORM_STEPS       :: 34
WORM_STEP        :: f32(5.0)   // segment length (worm length ~= STEPS*STEP)
WORM_REACH       :: 1          // regions a worm can reach -> neighbour radius to gather
WORM_RADIUS      :: f32(3.6)   // base tunnel half-width (walkable)

Worm_Seg :: struct {
	a, b:   rl.Vector3,
	ra, rb: f32,
}

WORM_CELL :: f32(12.0) // spatial-grid cell size for segment lookup

// A region's carved segments plus a uniform XZ grid bucketing them, so a density
// query tests only the handful of segments near the point instead of all of them.
@(private = "file")
Region :: struct {
	segs:    [dynamic]Worm_Seg,
	lo:      [2]f32,        // world origin of the grid (region min corner)
	gw:      int,           // cells per side
	buckets: [][dynamic]int, // gw*gw buckets of indices into segs
}

@(private = "file")
worm_cache: map[[2]int]Region

// worm_carve is queried from both the main thread (player collision) and the
// chunk-builder worker thread (meshing). This guards the lazily-built region
// cache. The lock is uncontended almost always (main queries are sparse), so the
// per-call cost on the worker's meshing hot path is negligible.
@(private = "file")
worm_mu: sync.Mutex

worm_region_of :: proc(x, z: f32) -> [2]int {
	return {int(math.floor(x / WORM_REGION)), int(math.floor(z / WORM_REGION))}
}

// Trace one region's worms, appending every segment to `out` (world-space).
@(private = "file")
gen_region_worms :: proc(rx, rz: int, seed: i64, out: ^[dynamic]Worm_Seg) {
	r: engine.Rng
	r.state =
		u64(seed) ~
		(u64(u32(rx)) * 0x9E3779B97F4A7C15) ~
		(u64(u32(rz)) * 0xD1B54A32D192ED03) ~
		0xCAFEBABEDEADBEEF
	if r.state == 0 do r.state = 1

	ox := f32(rx) * WORM_REGION
	oz := f32(rz) * WORM_REGION
	for wi in 0 ..< WORMS_PER_REGION {
		sx := ox + engine.rng_f32(&r) * WORM_REGION
		sz := oz + engine.rng_f32(&r) * WORM_REGION
		surf := height_at(sx, sz, seed)

		// The first worm of a region is an "entrance worm": it starts just under
		// the surface and dives steeply in, so its capsule breaches the ground and
		// opens a way down into the network. The rest start deeper and wander.
		entrance := wi == 0
		start_depth := entrance ? 1.0 : 4 + engine.rng_f32(&r) * 26
		pos := rl.Vector3{sx, surf - f32(start_depth), sz}

		yaw := engine.rng_f32(&r) * math.TAU
		// entrances dive steeply to punch a shaft; regular worms stay gentle so
		// their floors are walkable (steep smooth tunnels are impossible to climb).
		pitch := entrance ? -(0.5 + engine.rng_f32(&r) * 0.3) : (engine.rng_f32(&r) - 0.5) * 0.5
		rad := WORM_RADIUS
		chamber := 0 // remaining segments of an active cavern widening
		for step in 0 ..< WORM_STEPS {
			dir := rl.Vector3 {
				math.cos(pitch) * math.cos(yaw),
				math.sin(pitch),
				math.cos(pitch) * math.sin(yaw),
			}
			next := pos + dir * WORM_STEP
			nrad := WORM_RADIUS * (0.85 + engine.rng_f32(&r) * 0.4)

			// Caverns: a short RUN of moderately-wider, flat-floored segments —
			// an elongated walkable chamber, not a single giant hollow orb.
			if chamber == 0 && step > 2 && engine.rng_f32(&r) < 0.14 {
				chamber = 3 + int(engine.rng_f32(&r) * 3) // 3..5 segments long
			}
			if chamber > 0 {
				nrad *= 1.5 // wider than a tunnel, far smaller than the old 2.3x orbs
				chamber -= 1
			}

			append(out, Worm_Seg{pos, next, rad, nrad})
			pos = next
			rad = nrad

			// wander. Keep pitch gentle so floors stay climbable; flatten hard
			// inside chambers so a cavern has a broad walkable floor.
			yaw += (engine.rng_f32(&r) - 0.5) * 0.8
			if chamber > 0 {
				pitch *= 0.5
			} else {
				pitch += (engine.rng_f32(&r) - 0.5) * 0.35 - 0.02
			}
			lo := (entrance && step < 4) ? f32(-0.9) : -0.38 // let the entrance shaft dive; rest gentle
			pitch = clamp(pitch, lo, 0.38)
		}
	}
}

@(private = "file")
seg_overlaps_region :: proc(s: Worm_Seg, rx, rz: int) -> bool {
	lo_x := f32(rx) * WORM_REGION
	lo_z := f32(rz) * WORM_REGION
	m := max(s.ra, s.rb) + 1
	minx := min(s.a.x, s.b.x) - m
	maxx := max(s.a.x, s.b.x) + m
	minz := min(s.a.z, s.b.z) - m
	maxz := max(s.a.z, s.b.z) + m
	return maxx >= lo_x && minx <= lo_x + WORM_REGION && maxz >= lo_z && minz <= lo_z + WORM_REGION
}

// Build (once, cached) the segment list + spatial grid for region (rx,rz): the
// union of all worms from itself and its neighbours whose capsules overlap it.
@(private = "file")
region_of :: proc(rx, rz: int, seed: i64) -> ^Region {
	key := [2]int{rx, rz}
	if reg, ok := &worm_cache[key]; ok do return reg

	reg: Region
	reg.lo = {f32(rx) * WORM_REGION, f32(rz) * WORM_REGION}
	reg.gw = int(math.ceil(WORM_REGION / WORM_CELL))
	reg.buckets = make([][dynamic]int, reg.gw * reg.gw)

	scratch: [dynamic]Worm_Seg
	for dz in -WORM_REACH ..= WORM_REACH {
		for dx in -WORM_REACH ..= WORM_REACH {
			clear(&scratch)
			gen_region_worms(rx + dx, rz + dz, seed, &scratch)
			for s in scratch {
				if seg_overlaps_region(s, rx, rz) do append(&reg.segs, s)
			}
		}
	}
	delete(scratch)

	// bucket each segment into every grid cell its (radius-expanded) AABB covers
	for s, si in reg.segs {
		m := max(s.ra, s.rb)
		minx := min(s.a.x, s.b.x) - m
		maxx := max(s.a.x, s.b.x) + m
		minz := min(s.a.z, s.b.z) - m
		maxz := max(s.a.z, s.b.z) + m
		cx0 := clamp(int((minx - reg.lo.x) / WORM_CELL), 0, reg.gw - 1)
		cx1 := clamp(int((maxx - reg.lo.x) / WORM_CELL), 0, reg.gw - 1)
		cz0 := clamp(int((minz - reg.lo.y) / WORM_CELL), 0, reg.gw - 1)
		cz1 := clamp(int((maxz - reg.lo.y) / WORM_CELL), 0, reg.gw - 1)
		if maxx < reg.lo.x || minx > reg.lo.x + WORM_REGION do continue
		if maxz < reg.lo.y || minz > reg.lo.y + WORM_REGION do continue
		for cz in cz0 ..= cz1 {
			for cx in cx0 ..= cx1 {
				append(&reg.buckets[cz * reg.gw + cx], si)
			}
		}
	}

	worm_cache[key] = reg
	return &worm_cache[key]
}

@(private = "file")
point_capsule_signed :: proc(p: rl.Vector3, s: Worm_Seg) -> f32 {
	ab := s.b - s.a
	ap := p - s.a
	denom := rl.Vector3DotProduct(ab, ab)
	t := denom > 0 ? clamp(rl.Vector3DotProduct(ap, ab) / denom, 0, 1) : 0
	closest := s.a + ab * t
	rad := s.ra + (s.rb - s.ra) * t
	return rad - rl.Vector3Length(p - closest) // >0 inside the tunnel
}

// How far a point is inside the cave network (>0 = air), as a signed distance.
// Only the segments bucketed into the point's grid cell are tested.
worm_carve :: proc(x, y, z: f32, seed: i64) -> f32 {
	sync.mutex_lock(&worm_mu)
	defer sync.mutex_unlock(&worm_mu)
	rc := worm_region_of(x, z)
	reg := region_of(rc.x, rc.y, seed)
	cx := clamp(int((x - reg.lo.x) / WORM_CELL), 0, reg.gw - 1)
	cz := clamp(int((z - reg.lo.y) / WORM_CELL), 0, reg.gw - 1)
	bucket := reg.buckets[cz * reg.gw + cx]
	p := rl.Vector3{x, y, z}
	best := f32(-1e9)
	for si in bucket {
		v := point_capsule_signed(p, reg.segs[si])
		if v > best do best = v
	}
	return best
}
