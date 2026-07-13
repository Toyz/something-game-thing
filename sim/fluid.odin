package sim

// The fluid simulation — the heart of the rewrite. Water is REAL state: a grid of
// cells (streamed around the player) each holding a water DEPTH. Every tick, water
// flows to lower-SURFACE (terrain+water) neighbours; rain and mountain springs add
// it; the sea is a fixed reservoir that absorbs whatever drains in. Rivers, lakes,
// waterfalls and flooding all EMERGE — nothing is hand-authored.
//
// Virtual-pipe / shallow-water model (Jacobi-style, delta-buffered so it's stable
// and order-independent). Terrain height per cell is cached at chunk creation, so
// a tick is just array arithmetic — cheap enough to run every frame.

import "core:math"

FCELL       :: f32(2.0) // world units per fluid cell
FN          :: 16       // cells per chunk side (CHUNK / FCELL = 32 / 2)
FLUID_R     :: 7        // fluid-chunk radius around the player
RAIN_RATE   :: f32(0.06)
EVAP_RATE   :: f32(0.006) // drains thin films off slopes but leaves through-flow for rivers
FLOW_K      :: f32(0.30)  // fraction of surface-difference moved per tick (slower -> channels pond deeper)
SPRING_H    :: f32(30.0)  // springs only in the high country
SPRING_RATE :: f32(1.0)   // strong, but SPARSE (see fluid_step) -> point sources -> rivers
MIN_WATER   :: f32(0.30)  // below this a cell reads as dry -> only real water bodies render, not thin conforming films
// River carving is done by the DRAINAGE NETWORK (river.odin), computed once at
// world creation — the correct tool for dendritic rivers. The old per-tick
// shallow-water erosion is gated OFF: it only deepened local minima into pits
// because a flux-direction flow field can't route water across a whole basin to
// the sea. The drainage network does that globally, so real river valleys are cut
// into the terrain and the fluid simply flows down them.
EROSION_ON  :: false
KC          :: f32(1.2)  // (dead unless EROSION_ON) sediment capacity coefficient
KS          :: f32(0.5)  // erosion (dissolving) rate
KD          :: f32(0.4)  // deposition rate
MAX_EROSION :: f32(8.0)  // deepest incision
SED_ADV     :: f32(2.0)  // sediment advection distance scale

Fluid_Chunk :: struct {
	depth:  [FN * FN]f32,
	terr:   [FN * FN]f32,     // cached BASE terrain height at each cell centre
	erode:  [FN * FN]f32,     // terrain delta: <0 eroded (channels), >0 deposited (deltas)
	sed:    [FN * FN]f32,     // suspended sediment carried by the water
	sed2:   [FN * FN]f32,     // scratch (reused to smooth the surface)
	delta:  [FN * FN]f32,     // scratch flux accumulator
	surf_s: [FN * FN]f32,     // SMOOTHED water surface level (bed+depth, relaxed) for rendering
	vel:    [FN * FN][2]f32,  // flow velocity (outflow vector) — drives the water render
}

SURF_SMOOTH :: 4 // passes relaxing the rendered water surface toward a coherent level
SMOOTH_R    :: 5 // only smooth chunks within this radius of the player (perf; far water is fogged)

Fluid :: struct {
	chunks: map[[2]int]^Fluid_Chunk,
}

fluid_init :: proc(f: ^Fluid) {f.chunks = make(map[[2]int]^Fluid_Chunk)}

fluid_destroy :: proc(f: ^Fluid) {
	for _, fc in f.chunks do free(fc)
	delete(f.chunks)
}

@(private)
fdiv :: proc(a, b: int) -> int {
	q := a / b
	if (a % b != 0) && ((a < 0) != (b < 0)) do q -= 1
	return q
}

@(private)
cell_world :: proc(gx, gz: int) -> (x, z: f32) {
	return (f32(gx) + 0.5) * FCELL, (f32(gz) + 0.5) * FCELL
}

@(private)
fchunk_of :: proc(gx, gz: int) -> (cc: [2]int, lx, lz: int) {
	cc = {fdiv(gx, FN), fdiv(gz, FN)}
	lx = gx - cc.x * FN
	lz = gz - cc.y * FN
	return
}

// depth at global cell (gx,gz); <0 means the chunk isn't loaded (boundary).
@(private)
cell_depth :: proc(f: ^Fluid, gx, gz: int) -> f32 {
	cc, lx, lz := fchunk_of(gx, gz)
	fc, ok := f.chunks[cc]
	if !ok do return -1
	return fc.depth[lz * FN + lx]
}
@(private)
cell_terr :: proc(f: ^Fluid, gx, gz: int) -> f32 {
	cc, lx, lz := fchunk_of(gx, gz)
	fc, ok := f.chunks[cc]
	if !ok do return 1e9
	i := lz * FN + lx
	return fc.terr[i] + fc.erode[i] // effective bed (eroded)
}
@(private)
add_delta :: proc(f: ^Fluid, gx, gz: int, amt: f32) {
	cc, lx, lz := fchunk_of(gx, gz)
	if fc, ok := f.chunks[cc]; ok do fc.delta[lz * FN + lx] += amt
}
@(private)
cell_sed :: proc(f: ^Fluid, gx, gz: int) -> f32 {
	cc, lx, lz := fchunk_of(gx, gz)
	if fc, ok := f.chunks[cc]; ok do return fc.sed[lz * FN + lx]
	return 0
}
@(private)
add_vel :: proc(f: ^Fluid, gx, gz: int, v: [2]f32) {
	cc, lx, lz := fchunk_of(gx, gz)
	if fc, ok := f.chunks[cc]; ok do fc.vel[lz * FN + lx] += v
}
@(private)
cell_bed :: proc(f: ^Fluid, gx, gz: int) -> (f32, bool) {
	cc, lx, lz := fchunk_of(gx, gz)
	if fc, ok := f.chunks[cc]; ok do return fc.terr[lz * FN + lx], true
	return 0, false
}
@(private)
cell_surf :: proc(f: ^Fluid, gx, gz: int) -> (f32, bool) {
	cc, lx, lz := fchunk_of(gx, gz)
	if fc, ok := f.chunks[cc]; ok do return fc.surf_s[lz * FN + lx], true
	return 0, false
}

fluid_step :: proc(w: ^World, dt: f32) {
	f := &w.fluid

	// player chunk (CHUNK-unit grid, aligned with terrain + fluid chunks)
	pc := [2]int{0, 0}
	if tf := get(&w.ecs, w.player, Transform); tf != nil {
		pc = {int(math.floor(tf.pos.x / 32.0)), int(math.floor(tf.pos.z / 32.0))}
	}

	// stream fluid chunks in; cache terrain once
	for dz in -FLUID_R ..= FLUID_R {
		for dx in -FLUID_R ..= FLUID_R {
			co := [2]int{pc.x + dx, pc.y + dz}
			if co in f.chunks do continue
			fc := new(Fluid_Chunk)
			for lz in 0 ..< FN {
				for lx in 0 ..< FN {
					gx := co.x * FN + lx
					gz := co.y * FN + lz
					wx, wz := cell_world(gx, gz)
					t := terrain_height(w, wx, wz) // CARVED bed: fluid flows down river valleys
					i := lz * FN + lx
					fc.terr[i] = t
					if t < WORLD_SEA_LEVEL do fc.depth[i] = WORLD_SEA_LEVEL - t // sea starts full
				}
			}
			f.chunks[co] = fc
		}
	}
	// evict far chunks
	rem: [dynamic][2]int
	defer delete(rem)
	for co, _ in f.chunks {
		if abs(co.x - pc.x) > FLUID_R + 1 || abs(co.y - pc.y) > FLUID_R + 1 do append(&rem, co)
	}
	for co in rem {
		free(f.chunks[co])
		delete_key(&f.chunks, co)
	}

	// ---- flow: compute flux into delta buffers (read old depth, write deltas) ----
	for _, fc in f.chunks {fc.delta = {};fc.vel = {}}
	ndx := [4]int{1, -1, 0, 0}
	ndz := [4]int{0, 0, 1, -1}
	for co, fc in f.chunks {
		for lz in 0 ..< FN {
			for lx in 0 ..< FN {
				i := lz * FN + lx
				d := fc.depth[i]
				if d <= MIN_WATER * 0.5 do continue
				gx := co.x * FN + lx
				gz := co.y * FN + lz
				H := fc.terr[i] + fc.erode[i] + d // surface over the ERODED bed
				fl: [4]f32
				out: f32 = 0
				for k in 0 ..< 4 {
					ngx := gx + ndx[k]
					ngz := gz + ndz[k]
					nd := cell_depth(f, ngx, ngz)
					if nd < 0 {
						// DOMAIN EDGE: outside acts as a sea-level sink, so water drains
						// off the simulated region instead of piling into a wall/spike.
						// (add_delta/add_vel to an unloaded chunk are no-ops -> it leaves.)
						diff := H - WORLD_SEA_LEVEL
						if diff > 0 {fl[k] = diff;out += diff}
						continue
					}
					diff := H - (cell_terr(f, ngx, ngz) + nd)
					if diff > 0 {fl[k] = diff;out += diff}
				}
				if out <= 0 do continue
				move := min(d * 0.5, out * FLOW_K) // cap for stability
				scale := move / out
				fc.delta[i] -= move
				for k in 0 ..< 4 {
					if fl[k] > 0 {
						amt := fl[k] * scale
						add_delta(f, gx + ndx[k], gz + ndz[k], amt)
						// through-flow: the moving water gives momentum to BOTH the
						// cell it leaves and the one it enters, so receiving cells
						// (basin edges) read the real flow, not zero.
						dv := [2]f32{f32(ndx[k]), f32(ndz[k])} * amt
						fc.vel[i] += dv
						add_vel(f, gx + ndx[k], gz + ndz[k], dv)
					}
				}
			}
		}
	}
	for _, fc in f.chunks {
		for i in 0 ..< FN * FN do fc.depth[i] += fc.delta[i]
	}

	// ---- hydraulic erosion: capacity-limited erosion/deposition ----
	when EROSION_ON {
	for co, fc in f.chunks {
		for lz in 0 ..< FN {
			for lx in 0 ..< FN {
				i := lz * FN + lx
				if fc.terr[i] < WORLD_SEA_LEVEL do continue // leave the seabed alone
				gx := co.x * FN + lx
				gz := co.y * FN + lz
				v := fc.vel[i]
				speed := math.sqrt(v.x * v.x + v.y * v.y)
				// slope of the (eroded) bed
				sx := (cell_terr(f, gx + 1, gz) - cell_terr(f, gx - 1, gz)) * 0.5
				sz := (cell_terr(f, gx, gz + 1) - cell_terr(f, gx, gz - 1)) * 0.5
				slope := math.sqrt(sx * sx + sz * sz)
				tilt := slope / math.sqrt(1 + slope * slope) // NO floor: flats -> ~0 capacity -> deposit (fills pits)
				cap := fc.depth[i] >= MIN_WATER ? KC * tilt * speed * min(fc.depth[i], 2.0) : 0
				s := fc.sed[i]
				if s < cap {
					amt := min(KS * (cap - s) * dt, MAX_EROSION + fc.erode[i]) // respect max incision
					if amt > 0 {fc.erode[i] -= amt;fc.sed[i] = s + amt}
				} else {
					amt := KD * (s - cap) * dt
					fc.erode[i] += amt
					fc.sed[i] = s - amt
				}
			}
		}
	}
	// ---- sediment advection: carry suspended sediment DOWNSTREAM (semi-Lagrangian),
	// so eroded material deposits in the valleys -> channels, not pits ----
	for co, fc in f.chunks {
		for lz in 0 ..< FN {
			for lx in 0 ..< FN {
				i := lz * FN + lx
				gx := co.x * FN + lx
				gz := co.y * FN + lz
				wx, wz := cell_world(gx, gz)
				v := fc.vel[i]
				ugx := int(math.floor((wx - v.x * dt * SED_ADV) / FCELL))
				ugz := int(math.floor((wz - v.y * dt * SED_ADV) / FCELL))
				fc.sed2[i] = cell_sed(f, ugx, ugz)
			}
		}
	}
	for _, fc in f.chunks do fc.sed = fc.sed2
	} // when EROSION_ON

	// ---- sources + sinks: rain, sparse springs, evaporation, sea reservoir ----
	rain := RAIN_RATE * w.climate.rain * dt
	for co, fc in f.chunks {
		for lz in 0 ..< FN {
			for lx in 0 ..< FN {
				i := lz * FN + lx
				t := fc.terr[i]
				if t < WORLD_SEA_LEVEL {
					fc.depth[i] = WORLD_SEA_LEVEL - t // sea: fixed reservoir, absorbs inflow
					continue
				}
				d := fc.depth[i] + rain - EVAP_RATE * dt
				// BASEFLOW: the drainage network feeds each channel cell, so water
				// issues along the river valleys and flows downstream to the sea.
				gx := co.x * FN + lx
				gz := co.y * FN + lz
				wx, wz := cell_world(gx, gz)
				d += river_source_at(&w.river, wx, wz) * dt
				fc.depth[i] = max(d, 0)
			}
		}
	}

	// ---- smoothed render surface: relax (bed+depth) toward a coherent level across
	// WET cells, so water reads as a surface instead of a field of per-cell spikes.
	// (Purely for rendering — the depth field itself is untouched, conservation holds.)
	for _, fc in f.chunks {
		for i in 0 ..< FN * FN do fc.surf_s[i] = fc.terr[i] + fc.depth[i]
	}
	sndx := [4]int{1, -1, 0, 0}
	sndz := [4]int{0, 0, 1, -1}
	for _ in 0 ..< SURF_SMOOTH {
		for co, fc in f.chunks {
			for lz in 0 ..< FN {
				for lx in 0 ..< FN {
					i := lz * FN + lx
					if fc.depth[i] <= MIN_WATER {
						fc.sed2[i] = fc.surf_s[i]
						continue
					}
					gx := co.x * FN + lx
					gz := co.y * FN + lz
					sum := fc.surf_s[i]
					cnt := f32(1)
					for k in 0 ..< 4 {
						if cell_depth(f, gx + sndx[k], gz + sndz[k]) > MIN_WATER {
							s, _ := cell_surf(f, gx + sndx[k], gz + sndz[k])
							sum += s
							cnt += 1
						}
					}
					fc.sed2[i] = sum / cnt
				}
			}
		}
		for _, fc in f.chunks do fc.surf_s = fc.sed2
	}
}

// Diagnostic: how much LAND (non-sea) water the sim holds — evidence of rivers/lakes.
fluid_stats :: proc(w: ^World) -> (wet_cells: int, max_depth: f32, deep_x, deep_z: f32) {
	for co, fc in w.fluid.chunks {
		for i in 0 ..< FN * FN {
			if fc.terr[i] >= WORLD_SEA_LEVEL && fc.depth[i] > MIN_WATER {
				wet_cells += 1
				if fc.depth[i] > max_depth {
					max_depth = fc.depth[i]
					lx := i % FN
					lz := i / FN
					deep_x, deep_z = cell_world(co.x * FN + lx, co.y * FN + lz)
				}
			}
		}
	}
	return
}

// Terrain incision (<=0) at (x,z): the river valleys the drainage network cut.
// terrain_height adds this to the base landscape, so channels appear in the land
// itself and the fluid (which caches terrain_height) flows down them.
fluid_erosion :: proc(w: ^World, x, z: f32) -> f32 {
	return river_carve_at(&w.river, x, z)
}

// Water depth at world (x,z), BILINEARLY interpolated over the 4 surrounding cell
// centres so the water surface is smooth, not blocky. (0 if none / unloaded.)
fluid_depth :: proc(w: ^World, x, z: f32) -> f32 {
	f := &w.fluid
	fx := x / FCELL - 0.5
	fz := z / FCELL - 0.5
	gx := int(math.floor(fx))
	gz := int(math.floor(fz))
	tx := fx - f32(gx)
	tz := fz - f32(gz)
	d :: proc(f: ^Fluid, gx, gz: int) -> f32 {v := cell_depth(f, gx, gz);return v < 0 ? 0 : v}
	d00 := d(f, gx, gz)
	d10 := d(f, gx + 1, gz)
	d01 := d(f, gx, gz + 1)
	d11 := d(f, gx + 1, gz + 1)
	a := d00 + (d10 - d00) * tx
	b := d01 + (d11 - d01) * tx
	return a + (b - a) * tz
}

// Flow velocity (world units/s) at (x,z) — the direction+speed the sim is moving
// water. Drives the water render so rivers visibly flow and lakes stay calm.
fluid_velocity :: proc(w: ^World, x, z: f32) -> [2]f32 {
	f := &w.fluid
	gx := int(math.floor(x / FCELL))
	gz := int(math.floor(z / FCELL))
	cc, lx, lz := fchunk_of(gx, gz)
	if fc, ok := f.chunks[cc]; ok do return fc.vel[lz * FN + lx]
	return {0, 0}
}

// The 2-unit fluid BED (cached cell terrain), bilinear. Smoother than sampling the
// 1-unit terrain_height, so the water surface built on it is a coherent level, not
// a film wrinkled onto every terrain bump. Falls back to fine terrain at map edges.
fluid_bed :: proc(w: ^World, x, z: f32) -> f32 {
	f := &w.fluid
	fx := x / FCELL - 0.5
	fz := z / FCELL - 0.5
	gx := int(math.floor(fx))
	gz := int(math.floor(fz))
	tx := fx - f32(gx)
	tz := fz - f32(gz)
	b00, o0 := cell_bed(f, gx, gz)
	b10, o1 := cell_bed(f, gx + 1, gz)
	b01, o2 := cell_bed(f, gx, gz + 1)
	b11, o3 := cell_bed(f, gx + 1, gz + 1)
	if !(o0 && o1 && o2 && o3) do return terrain_height(w, x, z)
	a := b00 + (b10 - b00) * tx
	b := b01 + (b11 - b01) * tx
	return a + (b - a) * tz
}

// Water surface height + whether there's water at (x,z): the sea plane below sea
// level, or the SMOOTHED fluid surface level where water has ponded.
fluid_surface :: proc(w: ^World, x, z: f32) -> (surf: f32, has_water: bool) {
	t := terrain_height(w, x, z)
	if t < WORLD_SEA_LEVEL do return WORLD_SEA_LEVEL, true
	d := fluid_depth(w, x, z)
	if d <= MIN_WATER do return t, false
	return fluid_level(w, x, z), true
}

// Bilinear over the SMOOTHED surface (surf_s). Falls back to bed+depth at edges.
fluid_level :: proc(w: ^World, x, z: f32) -> f32 {
	f := &w.fluid
	fx := x / FCELL - 0.5
	fz := z / FCELL - 0.5
	gx := int(math.floor(fx))
	gz := int(math.floor(fz))
	tx := fx - f32(gx)
	tz := fz - f32(gz)
	s00, o0 := cell_surf(f, gx, gz)
	s10, o1 := cell_surf(f, gx + 1, gz)
	s01, o2 := cell_surf(f, gx, gz + 1)
	s11, o3 := cell_surf(f, gx + 1, gz + 1)
	if !(o0 && o1 && o2 && o3) do return fluid_bed(w, x, z) + fluid_depth(w, x, z)
	a := s00 + (s10 - s00) * tx
	b := s01 + (s11 - s01) * tx
	return a + (b - a) * tz
}
