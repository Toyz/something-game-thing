package main

// M1 — Walk on the terrain. The camera is no longer free-flying: every frame we
// sample height_at under the player and snap to it (plus gravity + jump). This
// reuses the exact function that built the mesh, so the player always stands on
// the visible surface.

import "core:math"
import rl "vendor:raylib"

EYE_HEIGHT :: f32(1.7)
MOVE_SPEED :: f32(7.0)   // ~jogging; the world should feel big around the player
MOUSE_SENS :: f32(0.0025)
GRAVITY    :: f32(28.0)
JUMP_VEL   :: f32(9.0)
MAX_WALK_SLOPE :: f32(0.9) // steepest rise/run a walker can climb; cliffs block

// swimming
SWIM_DEPTH :: f32(1.2)  // water this deep (or more) -> swim instead of walk the floor
SWIM_SPEED :: f32(9.0)  // slower than walking
SWIM_ACCEL :: f32(20.0) // vertical paddle strength
BUOYANCY   :: f32(5.0)  // spring pulling an idle swimmer to the surface
WATER_DAMP :: f32(3.2)  // vertical drag in water

Player :: struct {
	pos:       rl.Vector3,
	yaw:       f32,
	pitch:     f32,
	vel_y:     f32,
	on_ground: bool,
	swimming:  bool, // in deep water this frame
	wading:    bool, // walking with feet in shallow water
	fly:       bool, // V toggles a free-fly debug mode
	camera:    rl.Camera3D,
}

// The medium the camera eye is in, so the renderer can pick the right filter.
Medium :: enum {
	Air,
	Water, // submerged in sea/lake, or a flooded (coastal) cave
	Cave,  // underground in an air-filled (dry) cave
}

// Which medium is the player's eye in this frame? Drives the adaptive camera
// (underwater tint vs. cave darkness vs. open air). A dry inland cave that dips
// below sea level reads as Cave, not Water — only sea-connected voids flood.
player_medium :: proc(p: Player, seed: i64) -> Medium {
	e := p.pos // pos is the eye
	if e.y < WATER_LEVEL && water_table(e.x, e.y, e.z, seed) do return .Water
	// Cave only when there's rock OVERHEAD (a real roof). An open canyon/slot that
	// a cave carved up to the surface is exposed to the sky, so it stays Air — no
	// cave darkness, and rain still falls into it.
	top := height_at(e.x, e.z, seed)
	if e.y < top - 2.5 {
		for y := e.y + 1.5; y < top; y += 2.0 {
			if density(e.x, y, e.z, seed) > 0 do return .Cave // solid roof above
		}
	}
	return .Air
}

init_player :: proc(seed: i64) -> Player {
	p: Player
	p.pos = {0, 0, 0}
	p.pos.y = height_at(0, 0, seed) + EYE_HEIGHT
	p.pitch = -0.15
	p.camera.up = {0, 1, 0}
	p.camera.fovy = 60
	p.camera.projection = .PERSPECTIVE
	return p
}

// Can the walker step to (nx,nz) from height `from_h` over horizontal distance
// `run`? Uphill steeper than MAX_WALK_SLOPE is blocked; downhill is always fine.
walkable :: proc(nx, nz, from_h, run: f32, seed: i64) -> bool {
	if run <= 0 do return true
	rise := height_at(nx, nz, seed) - from_h
	return rise <= MAX_WALK_SLOPE * run
}

// Find a beach: land just above the waterline with water nearby, nearest to the
// origin, facing out toward the water. With ~half the map underwater this always
// succeeds, so the player reliably spawns looking at the sea.
find_spawn :: proc(seed: i64) -> (pos: rl.Vector3, yaw: f32) {
	pos = {0, height_at(0, 0, seed), 0}
	yaw = 0
	best := f32(-1e18)
	radii := [3]f32{14, 24, 36}
	for gz := -500; gz <= 500; gz += 10 {
		for gx := -500; gx <= 500; gx += 10 {
			h := height_at(f32(gx), f32(gz), seed)
			if h < WATER_LEVEL + 0.5 || h > WATER_LEVEL + 6 do continue // just-above-water land
			wx, wz: f32
			found := false
			ring: for rad in radii {
				for a in 0 ..< 12 {
					ang := f32(a) / 12 * math.TAU
					c, s := math.cos(ang), math.sin(ang)
					if height_at(f32(gx) + c * rad, f32(gz) + s * rad, seed) < WATER_LEVEL {
						wx, wz = c, s
						found = true
						break ring
					}
				}
			}
			if !found do continue
			score := -(f32(gx) * f32(gx) + f32(gz) * f32(gz)) // prefer near origin
			if score > best {
				best = score
				pos = {f32(gx), h, f32(gz)}
				yaw = math.atan2(wx, wz)
			}
		}
	}
	return
}

move_wish :: proc(flat, right: rl.Vector3) -> rl.Vector3 {
	if g_headless do return {}
	w: rl.Vector3
	if rl.IsKeyDown(.W) do w += flat
	if rl.IsKeyDown(.S) do w -= flat
	if rl.IsKeyDown(.D) do w += right
	if rl.IsKeyDown(.A) do w -= right
	return w
}

player_forward :: proc(p: Player) -> rl.Vector3 {
	return {
		math.cos(p.pitch) * math.sin(p.yaw),
		math.sin(p.pitch),
		math.cos(p.pitch) * math.cos(p.yaw),
	}
}

update_player :: proc(p: ^Player, seed: i64, dt: f32) {
	if !g_headless && rl.IsKeyPressed(.V) do p.fly = !p.fly

	// mouse look
	md := g_headless ? rl.Vector2{} : rl.GetMouseDelta()
	p.yaw -= md.x * MOUSE_SENS
	p.pitch -= md.y * MOUSE_SENS
	p.pitch = clamp(p.pitch, -1.5, 1.5)

	fwd := player_forward(p^)
	flat := rl.Vector3Normalize(rl.Vector3{fwd.x, 0, fwd.z})
	right := rl.Vector3Normalize(rl.Vector3CrossProduct(flat, rl.Vector3{0, 1, 0}))

	terrain_h := height_at(p.pos.x, p.pos.z, seed)
	water_depth := WATER_LEVEL - terrain_h // >0 where the seabed is below sea level

	p.swimming = false
	p.wading = false

	if p.fly {
		spd := MOVE_SPEED * 3
		p.pos += move_wish(flat, right) * spd * dt
		if !g_headless && rl.IsKeyDown(.SPACE) do p.pos.y += spd * dt
		if !g_headless && rl.IsKeyDown(.LEFT_SHIFT) do p.pos.y -= spd * dt
		p.vel_y = 0
		p.on_ground = false
	} else if water_depth > SWIM_DEPTH {
		// SWIMMING — move in 3D along the look direction; buoyancy + paddle for depth.
		p.swimming = true
		wish: rl.Vector3
		if rl.IsKeyDown(.W) do wish += fwd
		if rl.IsKeyDown(.S) do wish -= fwd
		if rl.IsKeyDown(.D) do wish += right
		if rl.IsKeyDown(.A) do wish -= right
		moving := wish != (rl.Vector3{})
		if moving do p.pos += rl.Vector3Normalize(wish) * SWIM_SPEED * dt

		paddling := false
		if rl.IsKeyDown(.SPACE) {
			p.vel_y += SWIM_ACCEL * dt
			paddling = true
		} else if rl.IsKeyDown(.LEFT_SHIFT) {
			p.vel_y -= SWIM_ACCEL * dt
			paddling = true
		}
		if !moving && !paddling {
			// idle: gently bob just below the surface
			p.vel_y += (WATER_LEVEL - 0.25 - p.pos.y) * BUOYANCY * dt
		}
		p.vel_y -= p.vel_y * WATER_DAMP * dt // drag
		p.pos.y += p.vel_y * dt

		floor := terrain_h + 0.5
		if p.pos.y < floor {
			p.pos.y = floor
			if p.vel_y < 0 do p.vel_y = 0
		}
		p.on_ground = false
	} else {
		// WALKING with density collision — works on the surface AND inside caves
		// (floor = where density crosses 0 below the feet; walls/ceilings block).
		spd := MOVE_SPEED
		if terrain_h < WATER_LEVEL {
			p.wading = true
			spd *= 0.55
		}
		step := move_wish(flat, right)
		if step != (rl.Vector3{}) {
			step = rl.Vector3Normalize(step) * spd * dt
			// per-axis so the player slides along walls instead of dead-stopping
			if !blocked(p.pos.x + step.x, p.pos.y, p.pos.z, seed) do p.pos.x += step.x
			if !blocked(p.pos.x, p.pos.y, p.pos.z + step.z, seed) do p.pos.z += step.z
		}
		if p.on_ground && rl.IsKeyPressed(.SPACE) {
			p.vel_y = JUMP_VEL
			p.on_ground = false
		}
		p.vel_y -= GRAVITY * dt
		newy := p.pos.y + p.vel_y * dt
		feet := newy - EYE_HEIGHT
		df := density(p.pos.x, feet, p.pos.z, seed)
		if df > 0 {
			// feet in solid -> snap up to the floor (Newton step: floor is where
			// density crosses 0; d(density)/dy is ~ -1 near the surface).
			e :: f32(0.3)
			gy := (density(p.pos.x, feet + e, p.pos.z, seed) - density(p.pos.x, feet - e, p.pos.z, seed)) / (2 * e)
			rise := gy < -0.05 ? -df / gy : df
			p.pos.y = feet + rise + EYE_HEIGHT
			p.vel_y = 0
			p.on_ground = true
		} else {
			p.pos.y = newy
			p.on_ground = false
			// ceiling: if the head enters solid (cave roof), stop rising
			dh := density(p.pos.x, p.pos.y, p.pos.z, seed)
			if dh > 0 {
				p.pos.y -= dh
				if p.vel_y > 0 do p.vel_y = 0
			}
		}
	}

	p.camera.position = p.pos
	p.camera.target = p.pos + player_forward(p^)
}

// Is a horizontal destination blocked by solid rock? Sampled at chest and knee
// height — the knee sample sits a step above the feet, so small ledges are
// walkable while walls block.
blocked :: proc(x, eye_y, z: f32, seed: i64) -> bool {
	if density(x, eye_y - 0.3, z, seed) > 0 do return true             // chest
	if density(x, eye_y - EYE_HEIGHT + 0.6, z, seed) > 0 do return true // knee (step height ~0.6)
	return false
}
