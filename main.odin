package main

// Entry + platform loop. The loop advances the SIM (world_tick) then RENDERS a
// pure read of it. Fixed timestep while recording so motion is smooth.
//
//   ./surivial          play (mouse-look + WASD fly)
//   ./surivial rec      headless: record 300 frames to frames/ (for a webm)

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import rl "vendor:raylib"

import "sim"

WIN_W :: 1280
WIN_H :: 720

App :: struct {
	world:    ^sim.World,
	render:   Render,
	chunks:   Chunks,
	cam:      rl.Camera3D,
	headless: bool,
	inspect:  bool, // fixed-camera inspection shot (no auto-pan)
	captures: int,  // F2 screenshot counter
	drawn:    int,  // chunks drawn last frame (after culling)
}

// Cheap frustum-ish cull: draw a chunk if it's within draw distance and not well
// behind the camera. Halves+ the draw work at eye level.
DRAW_DIST :: f32(360.0)
chunk_visible :: proc(ch: Chunk, eye, fwd: rl.Vector3) -> bool {
	to := ch.center - eye
	d := rl.Vector3Length(to)
	if d > DRAW_DIST do return false
	if d < ch.radius * 2 do return true // always draw very near chunks
	return rl.Vector3DotProduct(to / d, fwd) > -0.35 // keep a margin behind the view
}

main :: proc() {
	mode := len(os.args) > 1 ? os.args[1] : "play"
	record := mode == "rec"
	shot := mode == "shot" // headless: warm up, settle, grab one shot.png, exit

	rl.SetConfigFlags({.MSAA_4X_HINT, .VSYNC_HINT})
	rl.SetTraceLogLevel(.WARNING)
	rl.InitWindow(WIN_W, WIN_H, "surivial")
	rl.SetTargetFPS(60)
	defer rl.CloseWindow()

	app: App
	app.world = sim.world_create(1337)
	defer sim.world_destroy(app.world)
	app.render = render_init()
	defer render_destroy(&app.render)
	chunks_init(&app.chunks)
	defer chunks_destroy(&app.chunks)
	app.headless = record || shot

	app.cam.up = {0, 1, 0}
	app.cam.fovy = 60
	app.cam.projection = .PERSPECTIVE

	if app.headless {
		// hover top-down over the HIGH COUNTRY (where springs feed rivers)
		peak := [2]f32{0, 0}
		ph := f32(-1e9)
		for gz := -220; gz <= 220; gz += 10 {
			for gx := -220; gx <= 220; gx += 10 {
				h := sim.terrain_height(app.world, f32(gx), f32(gz))
				if h > ph {ph = h;peak = {f32(gx), f32(gz)}}
			}
		}
		if tf := sim.get(&app.world.ecs, app.world.player, sim.Transform); tf != nil {
			tf.pos = {peak.x, ph + 42, peak.y}
			tf.pitch = -0.62 // oblique 3/4 view so river water catches the light
			// `./surivial shot X Z [YAW]` inspects a specific spot at eye level
			if len(os.args) >= 4 {
				ix := f32(strconv.atof(os.args[2]))
				iz := f32(strconv.atof(os.args[3]))
				th := sim.terrain_height(app.world, ix, iz)
				tf.pos = {ix, th + 2.2, iz} // player eye height
				tf.pitch = -0.12 // near-level so vertical water spikes stand out
				tf.yaw = len(os.args) >= 5 ? f32(strconv.atof(os.args[4])) : 0
				app.inspect = true
				surf, has := sim.fluid_surface(app.world, ix, iz)
				fmt.printfln(
					"INSPECT (%.0f,%.0f): terrain=%.2f  water=%v surf=%.2f depth=%.2f",
					ix, iz, th, has, surf, sim.fluid_depth(app.world, ix, iz),
				)
			}
		}
		// warm up the fluid sim so springs have carved rivers to the sea (headless
		// only — this blocks a few seconds, so PLAY boots instantly and fills live)
		warm := app.inspect ? 700 : 1500
		for _ in 0 ..< warm do sim.world_tick(app.world, 1.0 / 30.0)
		wet, mx, dx, dz := sim.fluid_stats(app.world)
		fmt.printfln(
			"fluid warm-up: %d land cells hold water (max depth %.1f at %.0f,%.0f)",
			wet, mx, dx, dz,
		)
	} else {
		rl.DisableCursor()
	}

	frame := 0
	for !rl.WindowShouldClose() {
		dt := app.headless ? f32(1.0 / 30.0) : rl.GetFrameTime() // fixed step headless -> deterministic time/motion
		sim.world_tick(app.world, dt)
		update_camera(&app, dt)
		chunks_stream(&app.chunks, app.world, app.cam.position)
		chunks_refresh_water(&app.chunks, app.world, app.cam.position, frame)
		render_frame(&app)
		if !app.headless && rl.IsKeyPressed(.F2) {
			// press F2 to capture what you see -> capture_NN.png in the repo root
			name := fmt.ctprintf("capture_%02d.png", app.captures)
			rl.TakeScreenshot(name)
			p := app.cam.position
			fmt.printfln("saved %s  (pos %.0f %.0f %.0f)", name, p.x, p.y, p.z)
			app.captures += 1
		}
		if record do rl.TakeScreenshot(fmt.ctprintf("frames/f%05d.png", frame))
		frame += 1
		if record && frame >= 300 do break
		if shot && frame >= 45 {rl.TakeScreenshot("shot.png");break} // let water refresh, then grab
	}
}

// Reads input, updates the PLAYER ENTITY's Transform (the source of truth), then
// builds the camera from it.
update_camera :: proc(app: ^App, dt: f32) {
	tf := sim.get(&app.world.ecs, app.world.player, sim.Transform)
	if tf == nil do return

	if !app.headless {
		md := rl.GetMouseDelta()
		tf.yaw -= md.x * 0.0025
		tf.pitch = clamp(tf.pitch - md.y * 0.0025, -1.5, 1.5)
	} else if !app.inspect {
		tf.yaw += dt * 0.06 // slow pan so the recording sweeps the world
	}

	fwd := rl.Vector3 {
		math.cos(tf.pitch) * math.sin(tf.yaw),
		math.sin(tf.pitch),
		math.cos(tf.pitch) * math.cos(tf.yaw),
	}
	flat := rl.Vector3Normalize(rl.Vector3{fwd.x, 0, fwd.z})
	right := rl.Vector3Normalize(rl.Vector3CrossProduct(flat, rl.Vector3{0, 1, 0}))
	spd := f32(22) * dt

	p := rl.Vector3(tf.pos)
	if !app.headless {
		w: rl.Vector3
		if rl.IsKeyDown(.W) do w += flat
		if rl.IsKeyDown(.S) do w -= flat
		if rl.IsKeyDown(.D) do w += right
		if rl.IsKeyDown(.A) do w -= right
		if rl.IsKeyDown(.SPACE) do w.y += 1
		if rl.IsKeyDown(.LEFT_SHIFT) do w.y -= 1
		p += w * spd
	}
	// headless just pans in place (no translation) so the warmed-up water stays in view
	tf.pos = p

	app.cam.position = p
	app.cam.target = p + fwd
}

render_frame :: proc(app: ^App) {
	cl := app.world.climate
	render_update(app.render, cl, app.cam.position, f32(app.world.time))
	ident := rl.Matrix(1)
	rl.BeginDrawing()
	rl.ClearBackground(sky_rgba(cl))
	rl.BeginMode3D(app.cam)
	fwd := rl.Vector3Normalize(app.cam.target - app.cam.position)
	drawn := 0
	visible: [dynamic]Chunk
	defer delete(visible)
	for _, ch in app.chunks.m {
		if !chunk_visible(ch, app.cam.position, fwd) do continue
		append(&visible, ch)
		rl.DrawMesh(ch.terr, app.render.terr_mat, ident)
		drawn += 1
	}
	rl.BeginBlendMode(.ALPHA)
	for ch in visible {
		if ch.has_water do rl.DrawMesh(ch.water, app.render.water_mat, ident)
	}
	rl.EndBlendMode()
	rl.EndMode3D()
	app.drawn = drawn
	rl.DrawFPS(10, 10)
	p := app.cam.position
	rl.DrawText(
		fmt.ctprintf(
			"pos %.0f %.0f %.0f   drawn %d/%d   t %.0f   [F2 shot]",
			p.x, p.y, p.z, app.drawn, len(app.chunks.m), app.world.time,
		),
		10, 34, 18, rl.RAYWHITE,
	)
	rl.EndDrawing()
}
