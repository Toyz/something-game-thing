package engine

// Environment: the whole per-frame world/lighting state derived from a single
// time value — sun direction, day/night factors, ambient + sun colours, fog,
// sky colour, wind and tide. The game advances `time` and reads these; it no
// longer hand-computes lighting in its main loop.

import "core:math"
import rl "vendor:raylib"

DAY_LENGTH :: f32(180.0) // seconds per full day — a slow, real-feeling sun (was a frantic 20s)

Environment :: struct {
	time:        f32,
	sun:         rl.Vector3, // direction TO the sun
	light_dir:   rl.Vector3, // direction the light travels (toward the ground)
	sun_h:       f32,        // clamped sun height 0..1
	day_t:       f32,        // 0 night .. 1 day
	night_f:     f32,        // 0 day .. 1 night
	sky_amb:     rl.Vector3, // hemisphere ambient (from sky)
	ground_amb:  rl.Vector3, // hemisphere ambient (ground bounce)
	sun_light:   rl.Vector3, // directional sun colour/intensity
	ambient4:    rl.Vector4, // ambient for the grass/water shaders
	sun_color:   rl.Vector3, // warm sun tint for water glitter
	sky_color:   rl.Vector3, // day/night sky colour (0..1) — clear + fog + water
	fog_color:     rl.Vector3,
	fog_density:   f32,
	wind_dir:      rl.Vector2, // prevailing wind direction (unit) — shared by all systems
	wind_strength: f32,        // gusting magnitude (~0.3 calm .. ~1.6 gale)
	wetness:       f32,        // precipitation intensity: 0 clear .. 1 heavy storm
	wave_scale:    f32,
	tide:          f32,
}

// One precipitation intensity (`wetness`); whether it falls as rain or snow is
// decided by ELEVATION downstream (warm low -> rain + puddles, cold high -> snow
// + cover). wet_force < 0 runs the slow weather cycle; >= 0 pins it (smoke tests).
env_update :: proc(e: ^Environment, time: f32, wet_force: f32 = -1) {
	e.time = time
	ang := time / DAY_LENGTH * math.TAU
	e.sun = rl.Vector3Normalize({math.cos(ang), math.sin(ang), 0.35})
	e.sun_h = clamp(e.sun.y, 0, 1)
	e.day_t = clamp((e.sun.y + 0.05) / 0.30, 0, 1)
	e.night_f = clamp((0.08 - e.sun.y) / 0.20, 0, 1)

	// the moon rides opposite the sun and lights the night
	moon := rl.Vector3Normalize({math.cos(ang + math.PI), math.sin(ang + math.PI), 0.30})
	moon_h := clamp(moon.y, 0, 1)

	// hemisphere ambient: warm daylight sky + a cool MOONLIT floor at night so the
	// world stays navigable (not pitch black) after dark
	amb_i := 0.16 + 0.32 * e.sun_h
	moon_amb := 0.12 * moon_h * e.night_f
	e.sky_amb = rl.Vector3{0.45, 0.55, 0.75} * amb_i + rl.Vector3{0.34, 0.42, 0.66} * moon_amb
	e.ground_amb = rl.Vector3{0.40, 0.34, 0.26} * amb_i + rl.Vector3{0.20, 0.24, 0.36} * moon_amb
	e.ambient4 = {e.sky_amb.x, e.sky_amb.y, e.sky_amb.z, 1}

	// directional light: the sun while it is up, the moon once it sets
	if e.sun.y > -0.06 {
		e.light_dir = -e.sun
		e.sun_light = rl.Vector3{1.0, 0.95, 0.85} * (0.12 + 1.05 * e.sun_h)
		e.sun_color = rl.Vector3{1.0, 0.96, 0.86} * (0.25 + 0.75 * e.sun_h)
	} else {
		e.light_dir = -moon
		e.sun_light = rl.Vector3{0.45, 0.55, 0.85} * (0.34 * moon_h * e.night_f) // cool moonlight
		e.sun_color = rl.Vector3{0.55, 0.66, 0.95} * (0.40 * moon_h)
	}

	day := rl.Vector3{0.529, 0.745, 0.922}
	night := rl.Vector3{0.047, 0.055, 0.118}
	e.sky_color = night + (day - night) * e.day_t

	// ---- the wind engine: one prevailing direction + layered gusts, shared by
	// grass, water, clouds and rain so a gust ripples through all of them together.
	// The direction WANDERS (slow rotation + wobble) so the wind visibly shifts
	// instead of holding one heading, and the strength swings wide so lulls and
	// surges are obvious.
	// Slow and weighty: the heading wanders over tens of seconds and gusts build
	// and fade over many seconds — fast wind reads as fake.
	wa := time * 0.02 + 0.5 * math.sin(time * 0.07) + 0.2 * math.sin(time * 0.17 + 1.3)
	e.wind_dir = {math.cos(wa), math.sin(wa)}
	gust :=
		0.70 +
		0.42 * math.sin(time * 0.13) +
		0.26 * math.sin(time * 0.33 + 1.7) +
		0.12 * math.sin(time * 0.75 + 0.6)
	e.wind_strength = clamp(gust, 0.25, 1.7)

	// ---- weather: a slow cycle that occasionally builds into rain
	if wet_force >= 0 {
		e.wetness = clamp(wet_force, 0, 1)
	} else {
		wcyc := math.sin(time * 0.021) + 0.5 * math.sin(time * 0.0073 + 2.1)
		e.wetness = clamp((wcyc - 0.72) * 3.0, 0, 1) // dry most of the time
	}
	e.fog_color = e.sky_color
	e.fog_density = 0.0032 // light atmospheric haze — distant terrain keeps its colour
	e.wave_scale = 0.55 + 0.7 * e.sun_h
	e.tide = 0.2 * math.sin(ang * 2)

	// storms: stronger wind, choppier seas, overcast/darker sky, thicker fog
	if e.wetness > 0 {
		w := e.wetness
		e.wind_strength *= 1 + 0.6 * w
		e.wave_scale *= 1 + 0.5 * w
		lum := (e.sky_color.x + e.sky_color.y + e.sky_color.z) / 3
		overcast := rl.Vector3{lum, lum, lum * 1.05} * 0.82
		e.sky_color = e.sky_color * (1 - 0.6 * w) + overcast * (0.6 * w)
		e.fog_color = e.sky_color
		e.fog_density += 0.02 * w
		e.sun_light *= 1 - 0.55 * w
		e.sun_color *= 1 - 0.4 * w
		e.sky_amb *= 1 - 0.3 * w
		e.ambient4 = {e.sky_amb.x, e.sky_amb.y, e.sky_amb.z, 1}
	}
}

env_sky_rgba :: proc(e: Environment) -> rl.Color {
	return {u8(e.sky_color.x * 255), u8(e.sky_color.y * 255), u8(e.sky_color.z * 255), 255}
}
