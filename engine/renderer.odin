package engine

// The Renderer owns every GPU subsystem and, more importantly, the *frame
// pipeline*: it runs the passes in order (shadow -> sky/clouds -> opaque ->
// transparent -> overlay) and calls back into the game at each pass through the
// Game hooks. The game never orders draws itself; it just fills geometry into
// the passes it cares about.

import rl "vendor:raylib"

Renderer :: struct {
	lighting: Lighting,
	shadow:   Shadow,
	sky:      Sky,
	clouds:   Clouds,
	water:    Water,
	grass:    Grass,
	rain:     Rain,
}

renderer_init :: proc() -> Renderer {
	return Renderer {
		lighting = make_lighting(),
		shadow = init_shadow(),
		sky = init_sky(),
		clouds = init_clouds(),
		water = init_water(),
		grass = init_grass(),
		rain = init_rain(),
	}
}

renderer_destroy :: proc(r: ^Renderer) {
	destroy_lighting(r.lighting)
	destroy_shadow(r.shadow)
	destroy_sky(r.sky)
	destroy_clouds(r.clouds)
	destroy_water(r.water)
	destroy_grass(r.grass)
	destroy_rain(r.rain)
}

// Run one full frame through the pipeline for `cam`, invoking the game's hooks.
renderer_frame :: proc(app: ^App, cam: rl.Camera3D, game: Game) {
	r := &app.renderer
	e := app.env

	// --- pass 1: sun shadow map (game draws its casters with r.shadow.depth_mat)
	shadow_begin(&r.shadow, e.light_dir, cam.position)
	if game.on_shadow != nil do game.on_shadow(app, game.ctx)
	shadow_end(&r.shadow)

	// gather dynamic lights from the ECS and bind the lighting uniforms once
	buf: [MAX_POINT_LIGHTS]Point_Light
	nl := gather_point_lights(&app.ecs, buf[:])
	update_lighting(
		r.lighting,
		e.light_dir, e.sky_amb, e.ground_amb, e.sun_light, cam.position, app.fog_color,
		app.fog_density, r.shadow.light_vp, r.shadow.rt.depth, buf[:nl],
		e.wetness, e.time,
	)

	// --- pass 2..N: the visible frame
	rl.BeginDrawing()
	rl.ClearBackground(app.clear_color)
	rl.BeginMode3D(cam)
	draw_sky(r.sky, cam.position, e.sun, e.day_t, e.night_f, e.time)
	draw_sky_bodies(cam.position, e.sun, e.sun_h)
	draw_clouds(r.clouds, cam.position, e.sun, e.day_t, e.time, e.wind_dir, e.wind_strength, e.wetness, e.night_f)
	if game.on_opaque != nil do game.on_opaque(app, game.ctx)      // terrain, props, grass
	if game.on_transparent != nil do game.on_transparent(app, game.ctx) // water
	// weather: 3D precipitation particles, depth-tested against the world and
	// culled below the terrain surface (no rain through cave roofs)
	draw_precip(&r.rain, cam.position, e.wind_dir, e.wind_strength, e.wetness, app.dt, app.sky_ground)
	rl.EndMode3D()
	if game.on_overlay != nil do game.on_overlay(app, game.ctx)    // screen tint, HUD
	rl.EndDrawing()
}
