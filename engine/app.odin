package engine

// App is the engine: it owns the window, the main loop, the Renderer, the ECS
// and the per-frame Environment. A game is not a main() that pokes the engine —
// it's a set of hooks (Game) the engine drives. app_run() owns the loop:
//   advance time -> update environment -> game.update -> renderer_frame(hooks).

import "core:fmt"
import rl "vendor:raylib"

// The game side of the loop. Any hook may be nil.
Game :: struct {
	ctx:            rawptr, // the game's own state, handed back to every hook
	start:          proc(app: ^App, ctx: rawptr),
	update:         proc(app: ^App, ctx: rawptr, dt: f32),
	camera:         proc(app: ^App, ctx: rawptr) -> rl.Camera3D,
	on_shadow:      proc(app: ^App, ctx: rawptr), // draw shadow casters (shadow.depth_mat)
	on_opaque:      proc(app: ^App, ctx: rawptr), // draw opaque world (lighting.material)
	on_transparent: proc(app: ^App, ctx: rawptr), // draw blended geometry (water)
	on_overlay:     proc(app: ^App, ctx: rawptr), // 2D overlays: screen tint, HUD
}

App_Config :: struct {
	width, height: i32,
	title:         cstring,
	max_frames:    int,     // >0: run this many frames then stop (headless/smoke)
	fixed_time:    f32,     // >0: freeze env time here (deterministic screenshots)
	screenshot:    cstring, // filename to grab on the last frame (or nil)
	// recording: dump every frame as PNG (for encoding a webm). Advances time by a
	// FIXED dt so motion (water/wind/rain) is smooth + deterministic, not frozen.
	record:        bool,
	record_dir:    cstring, // directory for the frame PNGs
	record_start:  f32,     // initial env time (kept bright; barely moves over the clip)
}

App :: struct {
	renderer:    Renderer,
	ecs:         ECS,
	env:         Environment,
	time:        f32,
	dt:          f32, // this frame's timestep (fixed while recording)
	frame:       int,
	config:      App_Config,
	// per-frame render context (defaults from env; the game may override each
	// frame in its update — e.g. an underwater tint).
	clear_color: rl.Color,
	fog_color:   rl.Vector3,
	fog_density: f32,
	rain_force:  f32, // <0: weather runs its own cycle; >=0: pin the precip intensity (smoke)
	// terrain height sampler (set by the game); precipitation below it is culled so
	// rain/snow doesn't fall through cave roofs or appear underground.
	sky_ground:  proc(x, z: f32) -> f32,
}

app_init :: proc(cfg: App_Config) -> App {
	w := cfg.width > 0 ? cfg.width : 1280
	h := cfg.height > 0 ? cfg.height : 720
	title := cfg.title != nil ? cfg.title : "engine"
	rl.SetConfigFlags({.MSAA_4X_HINT, .VSYNC_HINT})
	rl.SetTraceLogLevel(.WARNING)
	rl.InitWindow(w, h, title)
	rl.SetTargetFPS(60)
	a: App
	a.config = cfg
	a.rain_force = -1 // weather auto-cycles by default
	if cfg.record do a.time = cfg.record_start
	a.renderer = renderer_init()
	a.ecs = ecs_init()
	return a
}

app_destroy :: proc(a: ^App) {
	renderer_destroy(&a.renderer)
	ecs_destroy(&a.ecs)
	rl.CloseWindow()
}

app_run :: proc(app: ^App, game: Game) {
	if game.start != nil do game.start(app, game.ctx)

	for !rl.WindowShouldClose() {
		// recording uses a fixed timestep so the clip's motion is smooth and
		// independent of the (screenshot-slowed) real frame rate
		dt := app.config.record ? f32(1.0 / 30.0) : rl.GetFrameTime()
		app.dt = dt
		if app.config.record {
			app.time += dt // time advances (bright start) so weather/water animate
		} else {
			app.time = app.config.fixed_time > 0 ? app.config.fixed_time : app.time + dt
		}

		env_update(&app.env, app.time, app.rain_force)
		app.clear_color = env_sky_rgba(app.env)
		app.fog_color = app.env.fog_color
		app.fog_density = app.env.fog_density

		if game.update != nil do game.update(app, game.ctx, dt)

		cam: rl.Camera3D
		if game.camera != nil do cam = game.camera(app, game.ctx)
		renderer_frame(app, cam, game)

		if app.config.record {
			rl.TakeScreenshot(fmt.ctprintf("%s/f%05d.png", app.config.record_dir, app.frame))
		}
		free_all(context.temp_allocator)

		app.frame += 1
		if app.config.max_frames > 0 {
			if app.config.screenshot != nil && app.frame == app.config.max_frames - 1 {
				rl.TakeScreenshot(app.config.screenshot)
			}
			if app.frame >= app.config.max_frames do break
		}
	}
}
