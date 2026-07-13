package sim

// The drainage network — REAL river erosion. Rivers are not shallow-water pits;
// they are the dendritic channels water cuts as it drains a landscape toward the
// sea. We compute that the established, correct way, ONCE at world creation (it is
// a slow geological process — the fast per-tick fluid then just flows down what it
// cut):
//   1. sample the base terrain over a fixed grid,
//   2. priority-flood the depressions so every cell has a downhill path to an
//      outlet (edge or sea) — Barnes/Lehman/Mulla 2014,
//   3. route flow downhill (D8 steepest descent) and accumulate drainage area,
//   4. incise channels where enough area gathers (stream-power: more flow = deeper),
//   5. blur so channels have sloped banks, not one-cell slots.
// The carve is added to the terrain via fluid_erosion(), so the visible land is
// shaped by its own hydrology and the fluid fills the valleys it produced.

import "core:math"
import "core:slice"
import pq "core:container/priority_queue"

RIVER_N      :: 512                              // grid cells per side
RIVER_CELL   :: f32(3.0)                         // world units per cell
RIVER_HALF   :: f32(RIVER_N) * RIVER_CELL * 0.5  // world extent from origin (grid is centred)
RIVER_THRESH :: f32(90.0)                        // upstream cells gathered before a channel appears
RIVER_CUT    :: f32(1.45)                        // incision per log2 of drainage area
RIVER_MAX    :: f32(9.0)                          // deepest channel

River :: struct {
	carve:  []f32, // incision (<=0) per cell, RIVER_N*RIVER_N, row-major
	source: []f32, // baseflow injection rate (>0 on the channel network)
	ready:  bool,
}

SRC_RATE :: f32(0.5) // baseflow fed into each channel cell per second (tuned so channels fill + flow)

river_destroy :: proc(r: ^River) {delete(r.carve);delete(r.source)}

@(private)
river_idx :: proc(ix, iz: int) -> int {return iz * RIVER_N + ix}

// world (x,z) -> carve depth (<=0), bilinear. Outside the grid -> 0.
river_carve_at :: proc(r: ^River, x, z: f32) -> f32 {
	if !r.ready do return 0
	fx := (x + RIVER_HALF) / RIVER_CELL - 0.5
	fz := (z + RIVER_HALF) / RIVER_CELL - 0.5
	gx := int(math.floor(fx))
	gz := int(math.floor(fz))
	if gx < 0 || gz < 0 || gx >= RIVER_N - 1 || gz >= RIVER_N - 1 do return 0
	tx := fx - f32(gx)
	tz := fz - f32(gz)
	c := r.carve
	c00 := c[river_idx(gx, gz)]
	c10 := c[river_idx(gx + 1, gz)]
	c01 := c[river_idx(gx, gz + 1)]
	c11 := c[river_idx(gx + 1, gz + 1)]
	a := c00 + (c10 - c00) * tx
	b := c01 + (c11 - c01) * tx
	return a + (b - a) * tz
}

// baseflow injection rate at world (x,z): >0 on channel cells (nearest sample so
// the source stays crisply on the network), 0 off it.
river_source_at :: proc(r: ^River, x, z: f32) -> f32 {
	if !r.ready do return 0
	gx := int(math.floor((x + RIVER_HALF) / RIVER_CELL))
	gz := int(math.floor((z + RIVER_HALF) / RIVER_CELL))
	if gx < 0 || gz < 0 || gx >= RIVER_N || gz >= RIVER_N do return 0
	return r.source[river_idx(gx, gz)]
}

river_build :: proc(w: ^World) {
	n := RIVER_N
	total := n * n
	H := make([]f32, total)
	filled := make([]f32, total)
	accum := make([]f32, total)
	closed := make([]bool, total)
	w.river.carve = make([]f32, total)
	w.river.source = make([]f32, total)
	defer delete(H)
	defer delete(filled)
	defer delete(accum)
	defer delete(closed)

	// 1. sample the base landscape
	for iz in 0 ..< n {
		for ix in 0 ..< n {
			x := f32(ix) * RIVER_CELL - RIVER_HALF
			z := f32(iz) * RIVER_CELL - RIVER_HALF
			H[iz * n + ix] = terrain_base(w, x, z)
		}
	}

	// 2. priority flood — fill pits so every cell drains to an outlet
	Node :: struct {
		h: f32,
		i: i32,
	}
	q: pq.Priority_Queue(Node)
	pq.init(&q, proc(a, b: Node) -> bool {return a.h < b.h}, pq.default_swap_proc(Node), total)
	defer pq.destroy(&q)
	for i in 0 ..< total {
		ix := i % n
		iz := i / n
		if ix == 0 || iz == 0 || ix == n - 1 || iz == n - 1 || H[i] < WORLD_SEA_LEVEL {
			filled[i] = H[i]
			closed[i] = true
			pq.push(&q, Node{H[i], i32(i)})
		} else {
			filled[i] = 1e9
		}
	}
	EPS :: f32(0.002)
	dxs := [4]int{1, -1, 0, 0}
	dzs := [4]int{0, 0, 1, -1}
	for pq.len(q) > 0 {
		c := pq.pop(&q)
		ci := int(c.i)
		cix := ci % n
		ciz := ci / n
		for k in 0 ..< 4 {
			nx := cix + dxs[k]
			nz := ciz + dzs[k]
			if nx < 0 || nz < 0 || nx >= n || nz >= n do continue
			ni := nz * n + nx
			if closed[ni] do continue
			nh := max(H[ni], filled[ci] + EPS)
			filled[ni] = nh
			closed[ni] = true
			pq.push(&q, Node{nh, i32(ni)})
		}
	}

	// 3. flow accumulation — process cells high->low, pour drainage area into the
	// steepest-descent neighbour (single pass works because higher cells drain first)
	order := make([]Node, total)
	defer delete(order)
	for i in 0 ..< total do order[i] = Node{filled[i], i32(i)}
	slice.sort_by(order, proc(a, b: Node) -> bool {return a.h > b.h})
	for i in 0 ..< total do accum[i] = 1
	d8x := [8]int{1, -1, 0, 0, 1, 1, -1, -1}
	d8z := [8]int{0, 0, 1, -1, 1, -1, 1, -1}
	for node in order {
		ci := int(node.i)
		cix := ci % n
		ciz := ci / n
		best := -1
		bh := filled[ci]
		for k in 0 ..< 8 {
			nx := cix + d8x[k]
			nz := ciz + d8z[k]
			if nx < 0 || nz < 0 || nx >= n || nz >= n do continue
			ni := nz * n + nx
			if filled[ni] < bh {bh = filled[ni];best = ni}
		}
		if best >= 0 do accum[best] += accum[ci]
	}

	// 4. incise: channel depth grows with drainage area (stream-power), skip the sea.
	// Channel cells also become baseflow SOURCES, so the fluid fills the valleys and
	// carries the water downstream into rivers that grow toward the sea.
	carve := w.river.carve
	source := w.river.source
	for i in 0 ..< total {
		if H[i] < WORLD_SEA_LEVEL do continue
		a := accum[i]
		if a <= RIVER_THRESH do continue
		depth := RIVER_CUT * math.log2(a / RIVER_THRESH + 1)
		carve[i] = -min(depth, RIVER_MAX)
		source[i] = SRC_RATE
	}

	// 5. blur so channels get sloped banks instead of one-cell slots (1 pass -> keeps
	// them narrow + defined so they FILL to a river, not spread into a shallow wash)
	tmp := make([]f32, total)
	defer delete(tmp)
	for _ in 0 ..< 1 {
		for iz in 0 ..< n {
			for ix in 0 ..< n {
				s: f32 = 0
				cnt: f32 = 0
				for dz in -1 ..= 1 {
					for dx in -1 ..= 1 {
						nx := ix + dx
						nz := iz + dz
						if nx < 0 || nz < 0 || nx >= n || nz >= n do continue
						s += carve[nz * n + nx]
						cnt += 1
					}
				}
				tmp[iz * n + ix] = s / cnt
			}
		}
		copy(carve, tmp)
	}
	w.river.ready = true
}
