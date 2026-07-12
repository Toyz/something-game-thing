package main

// The game. It is NOT a render loop — the engine (engine.App) owns the window
// and the loop and drives the game through a set of hooks (engine.Game). The
// game just holds its world state and fills geometry into the render passes.
//
// Run `./surivial` to play, or `./surivial smoke` for a headless screenshot run.

import "core:fmt"
import "core:math"
import "core:os"
import rl "vendor:raylib"

import "engine"

WIN_W :: 1280
WIN_H :: 720

g_headless: bool // smoke/async runs: ignore stray window input so shots are deterministic
g_seed: i64      // world seed, for the terrain-height callbacks below

// Height down to which the sky is open at (x,z): the topmost SOLID surface. The
// engine culls precipitation below this, so rain falls into open canyons / cave
// slots (exposed to the sky) but never through a rock roof or underground.
game_sky_ground :: proc(x, z: f32) -> f32 {
	top := height_at(x, z, g_seed)
	if density(x, top - 0.5, z, g_seed) > 0 do return top // normal column: solid right under the surface
	for y := top - 0.5; y > top - CAVE_DEPTH; y -= 1.5 { // a cave breached the top -> find the exposed floor
		if density(x, y, z, g_seed) > 0 do return y
	}
	return top - CAVE_DEPTH
}

Game_State :: struct {
	world:   World,
	props:   Props,
	player:  Player,
	seed:    i64,
	lantern: engine.Entity,
	medium:  Medium, // what the camera eye is in this frame (air/water/cave)
	cave_f:  f32,    // smoothed 0..1 "in a cave" factor (eases the camera transition)
	water_f: f32,    // smoothed 0..1 "underwater" factor
	smoke:   bool,
	async:   bool, // headless run that streams via the worker (tests async load)
	snow:    bool, // headless snow-weather showcase
	night:   bool, // headless night-lighting showcase
	river:   bool, // headless river showcase (camera at the nearest river)
}

main :: proc() {
	gs := Game_State{seed = 1337}
	arg := len(os.args) > 1 ? os.args[1] : ""
	gs.snow = arg == "snow"
	gs.night = arg == "night"
	gs.river = arg == "river"
	gs.async = arg == "asmoke" || gs.snow || arg == "clear" || gs.night || gs.river // aerial surface streams
	gs.smoke = arg == "smoke" || gs.async
	g_headless = gs.smoke

	record := len(os.args) > 2 && os.args[2] == "rec" // `./surivial <mode> rec` -> record frames

	cfg := engine.App_Config{width = WIN_W, height = WIN_H, title = "surivial"}
	if gs.smoke {
		tod := gs.night ? engine.DAY_LENGTH * 0.675 : (gs.async ? engine.DAY_LENGTH * 0.11 : engine.DAY_LENGTH * 0.2)
		if record {
			cfg.record = true
			cfg.record_dir = "frames"
			cfg.record_start = tod
			cfg.max_frames = 300 // 10s at 30fps
		} else {
			cfg.max_frames = gs.async ? 900 : 180 // async needs wall-clock for the worker to fill
			cfg.fixed_time = tod // same sun angles, as a fraction of the (now longer) day
			cfg.screenshot = "smoke.png"
		}
	}

	app := engine.app_init(cfg)
	defer engine.app_destroy(&app)
	if arg == "clear" || gs.night || gs.river do app.rain_force = 0 // clear sky
	else if gs.async do app.rain_force = 0.85 // storm: rain low, snow on the peaks, full overcast

	engine.app_run(
		&app,
		engine.Game {
			ctx = &gs,
			start = game_start,
			update = game_update,
			camera = game_camera,
			on_shadow = game_on_shadow,
			on_opaque = game_on_opaque,
			on_transparent = game_on_transparent,
			on_overlay = game_on_overlay,
		},
	)

	if gs.smoke do smoke_report(app.renderer.lighting, app.renderer.water, app.renderer.grass, gs.world)
	destroy_world(&gs.world) // joins the chunk-builder worker, frees chunk GPU buffers
}

// ---- game hooks -----------------------------------------------------------

game_start :: proc(app: ^engine.App, ctx: rawptr) {
	gs := cast(^Game_State)ctx
	g_seed = gs.seed
	app.sky_ground = game_sky_ground // cull precipitation below the exposed surface
	if !gs.smoke do rl.DisableCursor()
	gs.world = init_world(gs.seed)
	gs.props = init_props()
	gs.lantern = engine.spawn(&app.ecs)

	gs.player = init_player(gs.seed)
	spawn_pos, spawn_yaw := find_spawn(gs.seed) // start at a coastline, water in view
	gs.player.pos = spawn_pos + {0, EYE_HEIGHT, 0}
	gs.player.yaw = spawn_yaw
	if gs.async {
		// async headless: aerial surface view so the streamed-in world is visible
		gs.player.fly = true
		if gs.river {
			// hover beside the nearest river channel and look at it
			if rv, ok := find_nearest_river(gs.seed, 600); ok {
				h := height_at(rv.x, rv.y, gs.seed)
				gs.player.pos = {rv.x - 26, h + 15, rv.y - 26}
				gs.player.yaw = math.PI * 0.25 // toward +x,+z (the channel)
				gs.player.pitch = -0.26
			} else {
				gs.player.pos.y = spawn_pos.y + 30
				gs.player.pitch = -0.30
			}
		} else if gs.snow {
			// hover over the highest nearby peak so the snow line + snowfall show
			peak := rl.Vector3{0, -1e9, 0}
			for gz := -260; gz <= 260; gz += 12 {
				for gx := -260; gx <= 260; gx += 12 {
					h := height_at(f32(gx), f32(gz), gs.seed)
					if h > peak.y do peak = {f32(gx), h, f32(gz)}
				}
			}
			gs.player.pos = {peak.x - 24, peak.y + 6, peak.z - 24}
			gs.player.yaw = math.PI * 0.25 // look toward the peak (+x,+z)
			gs.player.pitch = -0.10
		} else {
			gs.player.pos.y = spawn_pos.y + 30
			gs.player.yaw = spawn_yaw + math.PI
			gs.player.pitch = -0.30
		}
	} else if gs.smoke {
		gs.player.fly = true
		gs.player.pitch = 0.0
		// drop the camera inside a worm cave near spawn (lantern lights it)
		found := false
		search: for r := f32(20); r < 420; r += 10 {
			for a := 0; a < 24; a += 1 {
				ang := f32(a) / 24 * math.TAU
				px := spawn_pos.x + math.cos(ang) * r
				pz := spawn_pos.z + math.sin(ang) * r
				h := height_at(px, pz, gs.seed)
				for dy := f32(6); dy < 44; dy += 1.5 {
					py := h - dy
					// a DRY cave pocket (well inside air, above the sea water table)
					if density(px, py, pz, gs.seed) < -1.0 && !water_table(px, py, pz, gs.seed) {
						gs.player.pos = {px, py, pz}
						found = true
						break search
					}
				}
			}
		}
		if found {
			// aim down the tunnel: pick the heading with the most open air ahead
			p := gs.player.pos
			best_air, best_yaw := f32(-1), f32(0)
			for a := 0; a < 32; a += 1 {
				yaw := f32(a) / 32 * math.TAU
				dx, dz := math.cos(yaw), math.sin(yaw)
				air := f32(0)
				for d := f32(2); d < 30; d += 1.5 {
					if density(p.x + dx * d, p.y, p.z + dz * d, gs.seed) < 0 do air += 1.5
					else do break
				}
				if air > best_air {best_air = air; best_yaw = yaw}
			}
			gs.player.yaw = best_yaw
		} else {
			gs.player.pos.y = spawn_pos.y + 26
			gs.player.yaw = spawn_yaw + math.PI
			gs.player.pitch = -0.28
		}
	}

	if gs.smoke && !gs.async {
		world_preload(&gs.world, gs.player.pos) // full, deterministic load for the screenshot
	} else {
		// launch the background chunk builder now that the world exists at a stable
		// address (its worker holds &gs.world.streamer for the session). This is the
		// normal path for play (and for the asmoke async-load test).
		streamer_start(&gs.world.streamer, gs.seed)
	}
}

game_update :: proc(app: ^engine.App, ctx: rawptr, dt: f32) {
	gs := cast(^Game_State)ctx
	update_player(&gs.player, gs.seed, dt)
	update_chunks(&gs.world, gs.player.pos)

	e := app.env
	gs.medium = player_medium(gs.player, gs.seed)

	// Adaptive camera with a SMOOTH transition: ease the cave/water factors toward
	// the current medium so the fog + screen tint fade in and out over ~0.2s
	// instead of snapping (a hard cut on entering a cave looked cheap).
	k := min(dt * 5.0, 1)
	gs.cave_f += ((gs.medium == .Cave ? f32(1) : 0) - gs.cave_f) * k
	gs.water_f += ((gs.medium == .Water ? f32(1) : 0) - gs.water_f) * k

	// blend the render context from the open-air defaults toward cave, then water
	fc := app.fog_color
	fd := app.fog_density
	fc = lerp3(fc, {0.015, 0.02, 0.03}, gs.cave_f)
	fd = math.lerp(fd, f32(0.03), gs.cave_f)
	fc = lerp3(fc, {0.06, 0.24, 0.36}, gs.water_f)
	fd = math.lerp(fd, f32(0.02), gs.water_f)
	app.fog_color = fc
	app.fog_density = fd
	app.clear_color = lerp_color(app.clear_color, {16, 60, 92, 255}, gs.water_f)
	app.env.wetness *= 1 - gs.water_f // no rain underwater; roofed caves are handled per-drop by sky_ground

	// lantern: lights caves (bright warm pool), and comes on at night above ground
	in_cave := gs.cave_f > 0.4
	lantern_str := in_cave ? f32(2.4) : 1.1 * e.night_f
	lantern_rad := in_cave ? f32(46) : 34
	engine.add(&app.ecs, gs.lantern, engine.Transform{pos = gs.player.pos + {0, 1, 0}})
	engine.add(
		&app.ecs, gs.lantern,
		engine.Light{rl.Vector3{1.0, 0.72, 0.42} * lantern_str, lantern_rad, in_cave || e.night_f > 0.35},
	)
}

game_camera :: proc(app: ^engine.App, ctx: rawptr) -> rl.Camera3D {
	return (cast(^Game_State)ctx).player.camera
}

game_on_shadow :: proc(app: ^engine.App, ctx: rawptr) {
	gs := cast(^Game_State)ctx
	draw_shadow_casters(&app.renderer.shadow, gs.player.pos, gs.world, gs.props)
}

game_on_opaque :: proc(app: ^engine.App, ctx: rawptr) {
	gs := cast(^Game_State)ctx
	e := app.env
	cull := engine.cull_make(gs.player.camera, f32(WIN_W) / f32(WIN_H))
	draw_world(gs.world, app.renderer.lighting, cull)
	draw_props(gs.props, gs.world, app.renderer.lighting, gs.player.pos, cull)
	draw_grass(
		app.renderer.grass, gs.world, gs.player.pos, e.time, e.wind_dir, e.wind_strength * 0.32,
		e.light_dir, e.ambient4, app.fog_color, app.fog_density, e.sun_light, cull,
	)
}

game_on_transparent :: proc(app: ^engine.App, ctx: rawptr) {
	gs := cast(^Game_State)ctx
	e := app.env
	cull := engine.cull_make(gs.player.camera, f32(WIN_W) / f32(WIN_H))
	draw_water(
		app.renderer.water, gs.world, e.time, e.light_dir, gs.player.pos, app.fog_color,
		e.sun_color, e.wave_scale, e.tide, e.wind_dir, app.env.wetness, cull,
	)
}

game_on_overlay :: proc(app: ^engine.App, ctx: rawptr) {
	gs := cast(^Game_State)ctx
	// screen filters fade with the smoothed medium factors (no hard cut)
	if gs.water_f > 0.01 {
		rl.DrawRectangle(0, 0, WIN_W, WIN_H, rl.Color{20, 82, 120, u8(gs.water_f * 135)})
	}
	if gs.cave_f > 0.01 do cave_vignette(gs.cave_f)
	draw_hud(gs.player, gs.world, gs.medium)
}

// A dark edge vignette + faint cool tint — sells the enclosed, lantern-lit feel
// of being underground. `f` (0..1) fades it in/out with the cave transition.
cave_vignette :: proc(f: f32) {
	rl.DrawRectangle(0, 0, WIN_W, WIN_H, rl.Color{2, 6, 14, u8(26 * f)}) // faint cool wash
	d := rl.Color{0, 1, 4, u8(150 * f)}
	t := rl.Color{0, 1, 4, 0}
	b :: i32(110)
	rl.DrawRectangleGradientV(0, 0, WIN_W, b, d, t)             // top
	rl.DrawRectangleGradientV(0, WIN_H - b, WIN_W, b, t, d)     // bottom
	rl.DrawRectangleGradientH(0, 0, b, WIN_H, d, t)             // left
	rl.DrawRectangleGradientH(WIN_W - b, 0, b, WIN_H, t, d)     // right
}

// small blend helpers for the medium transition
lerp3 :: proc(a, b: rl.Vector3, t: f32) -> rl.Vector3 {
	return a + (b - a) * t
}
lerp_color :: proc(a, b: rl.Color, t: f32) -> rl.Color {
	return {
		u8(f32(a[0]) + (f32(b[0]) - f32(a[0])) * t),
		u8(f32(a[1]) + (f32(b[1]) - f32(a[1])) * t),
		u8(f32(a[2]) + (f32(b[2]) - f32(a[2])) * t),
		255,
	}
}

// ---- misc -----------------------------------------------------------------

draw_hud :: proc(p: Player, w: World, medium: Medium) {
	rl.DrawFPS(10, 10)
	state := "walk"
	if p.fly do state = "fly"
	else if p.swimming do state = "swim"
	else if p.wading do state = "wade"
	else if medium == .Cave do state = "cave"
	pc := world_chunk_of(p.pos.x, p.pos.z)
	info := fmt.ctprintf(
		"pos %.1f %.1f %.1f   chunk %d,%d   loaded %d   [%s]",
		p.pos.x, p.pos.y, p.pos.z, pc.x, pc.y, len(w.chunks), state,
	)
	rl.DrawText(info, 10, 34, 18, rl.RAYWHITE)
	rl.DrawText("WASD move  mouse look  SPACE jump/up  SHIFT dive  V fly  ESC quit", 10, WIN_H - 26, 18, rl.LIGHTGRAY)
}

// Headless smoke check: prints evidence each subsystem is live + world stats.
smoke_report :: proc(l: engine.Lighting, wt: engine.Water, g: engine.Grass, w: World) {
	trees, rocks, blades := 0, 0, 0
	for _, ch in w.chunks {
		trees += len(ch.trees)
		rocks += len(ch.rocks)
		blades += len(ch.grass)
	}
	land, sea := 0, 0
	for gx in -20 ..= 20 {
		for gz in -20 ..= 20 {
			if height_at(f32(gx) * 20, f32(gz) * 20, w.seed) >= WATER_LEVEL do land += 1
			else do sea += 1
		}
	}
	cair, ctot := 0, 0
	cols, entrances := 0, 0
	for gx := -160; gx <= 160; gx += 4 {
		for gz := -160; gz <= 160; gz += 4 {
			h := height_at(f32(gx), f32(gz), w.seed)
			if h < WATER_LEVEL do continue // only count land columns
			cols += 1
			// entrance = air within ~3u of the surface (a hole you can drop into)
			for dy := f32(1.5); dy <= 4; dy += 0.8 {
				if density(f32(gx), h - dy, f32(gz), w.seed) < 0 {
					entrances += 1
					break
				}
			}
			for dy := 4; dy <= 28; dy += 3 {
				ctot += 1
				if density(f32(gx), h - f32(dy), f32(gz), w.seed) < 0 do cair += 1
			}
		}
	}
	fmt.println("--- smoke report ---")
	fmt.printfln("lighting shader id=%d  water id=%d  grass id=%d", l.shader.id, wt.shader.id, g.shader.id)
	fmt.printfln("chunks=%d  trees=%d  rocks=%d  grass=%d", len(w.chunks), trees, rocks, blades)
	fmt.printfln("coverage: land=%d%% sea=%d%%", land * 100 / (land + sea), sea * 100 / (land + sea))
	fmt.printfln("caves: %d%% of sampled underground volume is open (air)", cair * 100 / max(ctot, 1))
	fmt.printfln("entrances: %d%% of land columns have a cave breach near the surface", entrances * 100 / max(cols, 1))
	rvr, rtot := 0, 0
	rmax := f32(0)
	for gx := -400; gx <= 400; gx += 6 {
		for gz := -400; gz <= 400; gz += 6 {
			rtot += 1
			c := river_carve(f32(gx), f32(gz), w.seed)
			if c > 0.3 {rvr += 1; if c > rmax do rmax = c}
		}
	}
	fmt.printfln("rivers: %d%% of sampled area is river channel (max carve %.1f)", rvr * 100 / max(rtot, 1), rmax)
}
