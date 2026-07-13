package sim

// Climate: the sun, wind, and weather that drive the world. Pure state derived
// from sim time; the fluid sim reads `rain` as a source term, rendering reads the
// sun/wind. Slow, weighty motion (a real-feeling day, gusts over seconds).

import "core:math"

DAY_LENGTH :: f64(180.0) // seconds per full day

Climate :: struct {
	sun:      [3]f32, // unit direction TO the sun
	sun_h:    f32,    // clamped sun height 0..1
	day_t:    f32,    // 0 night .. 1 day
	night_f:  f32,    // 0 day .. 1 night
	moon:     [3]f32, // unit direction TO the moon
	wind_dir: [2]f32, // prevailing wind (unit)
	wind_str: f32,    // gusting strength ~0.3..1.7
	rain:     f32,    // precipitation intensity 0..1 (fluid source term)
}

climate_init :: proc(c: ^Climate) {}

climate_update :: proc(c: ^Climate, time: f64) {
	t := f32(time)
	ang := f32(time / DAY_LENGTH * math.TAU)
	c.sun = norm3({math.cos(ang), math.sin(ang), 0.35})
	c.sun_h = clamp(c.sun.y, 0, 1)
	c.day_t = clamp((c.sun.y + 0.05) / 0.30, 0, 1)
	c.night_f = clamp((0.08 - c.sun.y) / 0.20, 0, 1)
	c.moon = norm3({math.cos(ang + math.PI), math.sin(ang + math.PI), 0.30})

	// wind: slow wandering heading + weighty gusts
	wa := t * 0.02 + 0.5 * math.sin(t * 0.07) + 0.2 * math.sin(t * 0.17 + 1.3)
	c.wind_dir = {math.cos(wa), math.sin(wa)}
	gust := 0.70 + 0.42 * math.sin(t * 0.13) + 0.26 * math.sin(t * 0.33 + 1.7)
	c.wind_str = clamp(gust, 0.25, 1.7)

	c.rain = 0.12 // Stage 2: light steady input; sparse springs feed the rivers (cycle in Stage 4)
}
