package engine

// Precipitation: a real 3D particle simulation (rain OR snow), not a screen
// overlay. A pool of drops lives in a box that follows the camera; every frame
// each is advected by gravity + the shared wind and, when it leaves the box,
// recycles to the top. Drawn INSIDE the 3D pass with depth-testing on, so hills
// occlude precip behind them and near particles read bigger than far ones.
//
// Rain falls fast in long thin streaks; snow falls slowly in short white flakes
// that flutter sideways. The same pool morphs between them by `snow_amt`.

import "core:math"
import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

RAIN_MAX  :: 4200      // particle pool (scaled down by intensity each frame)
RAIN_BOX  :: f32(30.0) // horizontal half-extent of the volume around the camera
RAIN_TOP  :: f32(30.0) // column height above the camera
RAIN_BOT  :: f32(26.0) // depth below the camera before a particle recycles
RAIN_FALL :: f32(24.0) // rain fall speed (units/s)
SNOW_FALL :: f32(4.5)  // snow fall speed — much slower, drifts down
PRECIP_SNOW_LO :: f32(38.0) // below this elevation precip falls as rain
PRECIP_SNOW_HI :: f32(46.0) // above this it falls as snow (matches the terrain shader + snow line)

@(private = "file")
smoothstep_f :: proc(e0, e1, x: f32) -> f32 {
	t := clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
}

Rain :: struct {
	pos:   [RAIN_MAX]rl.Vector3,
	rnd:   [RAIN_MAX]f32, // per-particle random (speed/length/opacity/phase variation)
	t:     f32,           // accumulated time (flutter/wobble phase)
	rng:   Rng,
	ready: bool,
}

init_rain :: proc() -> Rain {
	return Rain{rng = Rng{state = 0x9E3779B97F4A7C15}}
}

@(private = "file")
rain_scatter :: proc(rn: ^Rain, cam: rl.Vector3, top_only: bool) -> rl.Vector3 {
	y: f32
	if top_only {
		y = cam.y + RAIN_TOP
	} else {
		y = cam.y - RAIN_BOT + rng_f32(&rn.rng) * (RAIN_TOP + RAIN_BOT)
	}
	return {
		cam.x + (rng_f32(&rn.rng) * 2 - 1) * RAIN_BOX,
		y,
		cam.z + (rng_f32(&rn.rng) * 2 - 1) * RAIN_BOX,
	}
}

// Tick + draw precipitation. Call INSIDE BeginMode3D so it is depth-tested
// against the world. `precip` is the storm intensity (0..1); whether each drop
// is RAIN or SNOW is decided by its own elevation — rain low, snow high — so a
// single storm rains on the coast and snows on the peaks. Cheap no-op when clear.
draw_precip :: proc(
	rn: ^Rain,
	cam: rl.Vector3,
	wind_dir: rl.Vector2,
	wind_strength, precip, dt: f32,
	ground: proc(x, z: f32) -> f32 = nil,
) {
	if precip <= 0.002 do return
	if !rn.ready {
		for i in 0 ..< RAIN_MAX {
			rn.pos[i] = rain_scatter(rn, cam, false)
			rn.rnd[i] = rng_f32(&rn.rng)
		}
		rn.ready = true
	}
	rn.t += dt
	n := int(f32(RAIN_MAX) * clamp(precip, 0, 1))
	base_a := clamp(precip, 0, 1) * 175
	rainCol := rl.Vector3{175, 197, 224}
	snowCol := rl.Vector3{236, 240, 248}

	rlgl.DisableDepthMask() // test depth (hills occlude), but don't write it
	rl.BeginBlendMode(.ALPHA)
	for i in 0 ..< n {
		p := rn.pos[i]
		ri := rn.rnd[i] // stable per-particle random

		// Rain-vs-snow is decided by the TERRAIN elevation below the particle, not
		// the particle's own height — otherwise a tall column over the lowlands
		// would show snow up top and rain below in the same spot. Also reused as
		// the cull floor.
		gh := f32(-1e30)
		alt := p.y
		if ground != nil {
			gh = ground(p.x, p.z)
			alt = gh
		}
		sf := smoothstep_f(PRECIP_SNOW_LO, PRECIP_SNOW_HI, alt) // 0 rain .. 1 snow

		// per-particle spread so the field never looks like a fixed grid
		fall := math.lerp(RAIN_FALL, SNOW_FALL, sf) * (0.78 + 0.5 * ri)
		windmul := math.lerp(f32(7), f32(3.5), sf)
		vel := rl.Vector3{wind_dir.x * wind_strength * windmul, -fall, wind_dir.y * wind_strength * windmul}
		p += vel * dt
		if p.y < cam.y - RAIN_BOT || abs(p.x - cam.x) > RAIN_BOX || abs(p.z - cam.z) > RAIN_BOX {
			p = rain_scatter(rn, cam, true)
		}
		rn.pos[i] = p

		// horizontal wobble: snow flutters wide; rain wobbles subtly with the gusts,
		// each particle on its own phase/rate so motion looks turbulent, not locked
		amp := sf * 0.7 + (1 - sf) * wind_strength * 0.14
		ph := f32(i) * 1.7
		d := p
		d.x += math.sin(rn.t * (0.5 + ri * 0.5) + ph) * amp
		d.z += math.cos(rn.t * (0.4 + ri * 0.6) + ph) * amp

		// cull anything below the topmost solid surface: rain falls INTO open
		// canyons/cave slots (exposed to sky) but never through a rock roof.
		if ground != nil && d.y < gh do continue

		streak := rl.Vector3Normalize(vel) * math.lerp(RAIN_FALL * 0.045, f32(0.09), sf) * (0.7 + 0.6 * ri)
		cc := rainCol * (1 - sf) + snowCol * sf
		aa := u8(base_a * (0.5 + 0.5 * ri))
		rl.DrawLine3D(d, d - streak, rl.Color{u8(cc.x), u8(cc.y), u8(cc.z), aa})
	}
	rl.EndBlendMode()
	rlgl.EnableDepthMask()
}

destroy_rain :: proc(rn: Rain) {}
