package main

// Rendering: shaders + materials whose uniforms are a pure read of sim state
// (the climate's sun/moon/wind). No world logic here.

import "core:c"
import rl "vendor:raylib"

import "sim"

TERR_VS: cstring : `#version 330
in vec3 vertexPosition;
in vec3 vertexNormal;
in vec4 vertexColor;
uniform mat4 mvp;
uniform mat4 matModel;
uniform mat4 matNormal;
out vec3 fN; out vec4 fC; out vec3 fP;
void main() {
    fC = vertexColor;
    fN = normalize((matNormal * vec4(vertexNormal, 0.0)).xyz);
    fP = (matModel * vec4(vertexPosition, 1.0)).xyz;
    gl_Position = mvp * vec4(vertexPosition, 1.0);
}`

TERR_FS: cstring : `#version 330
in vec3 fN; in vec4 fC; in vec3 fP;
uniform vec3 lightDir;    // direction light travels
uniform vec3 sunColor;    // directional colour+intensity (sun by day, moon by night)
uniform vec3 skyAmbient;
uniform vec3 groundAmbient;
uniform vec3 fogColor;
uniform vec3 viewPos;
out vec4 finalColor;
void main() {
    vec3 N = normalize(fN);
    vec3 L = -normalize(lightDir);
    float ndl = max(dot(N, L), 0.0);
    vec3 ambient = mix(groundAmbient, skyAmbient, 0.5 + 0.5 * N.y);
    vec3 col = fC.rgb * (ambient + sunColor * ndl);
    float d = length(viewPos - fP);
    float fog = clamp(1.0 - exp(-0.0032 * d), 0.0, 1.0);
    col = mix(col, fogColor, fog);
    finalColor = vec4(col, 1.0);
}`

WATER_VS: cstring : `#version 330
in vec3 vertexPosition;
in vec2 vertexTexCoord;   // .x = depth
in vec3 vertexNormal;     // baked FLOW velocity (vx, 0, vz) from the sim
uniform mat4 mvp;
uniform float time;
out vec3 wP; out float wD; out vec2 wF;
void main() {
    vec3 p = vertexPosition;
    float depth = vertexTexCoord.x;
    wF = vertexNormal.xz;
    // gentle continuous swell everywhere there's water (smooth global waves only —
    // no per-cell flow term, which aliased into a fine grid pattern)
    p.y += (sin(p.x*0.13 + time*0.8) + sin(p.z*0.16 - time*0.65)) * 0.04 * smoothstep(0.05,1.2,depth);
    wP = p; wD = depth;
    gl_Position = mvp * vec4(p, 1.0);
}`

WATER_FS: cstring : `#version 330
in vec3 wP; in float wD; in vec2 wF;
uniform float time;
uniform vec3 viewPos;
uniform vec3 lightDir;
uniform vec3 sunColor;
uniform vec3 skyColor;
out vec4 finalColor;
void main() {
    if (wD <= 0.02) discard;
    float fs = length(wF);
    // smooth, LOW-frequency wave normal — 2 broad octaves, phase from world position
    // + time only (no per-cell flow term, which produced the moiré/circuit pattern)
    vec2 s = vec2(0.0);
    for (int i=0;i<2;i++){ float fi=float(i);
        float k = 0.20*pow(2.1,fi);
        vec2 dir = vec2(cos(fi*2.4+0.6), sin(fi*2.4+0.6));
        float ph = k*dot(dir, wP.xz) - time*(0.5+0.35*fi);
        s += dir * (0.05/pow(1.9,fi)) * cos(ph); }
    vec3 N = normalize(vec3(-s.x, 1.0, -s.y));
    vec3 V = normalize(viewPos - wP);
    vec3 L = -normalize(lightDir);
    // body: bright shallow teal -> deeper blue, SMOOTHSTEP ramp so per-cell depth
    // variation barely registers (no diamond banding)
    vec3 shal = vec3(0.33, 0.60, 0.66);
    vec3 deep = vec3(0.09, 0.30, 0.48);
    vec3 body = mix(shal, deep, smoothstep(0.0, 7.0, wD));
    float fres = 0.04 + 0.32*pow(1.0-max(dot(N,V),0.0), 4.0);   // soft sky reflection
    vec3 col = mix(body, skyColor, fres);
    float spec = pow(max(dot(reflect(-L,N),V),0.0), 80.0);      // soft sun glint
    col += sunColor * spec * 0.22;
    // flowing water: soft, low-frequency brightening along the current (no fine pattern)
    if (fs > 0.05) {
        vec2 fd = wF/fs;
        float streak = 0.5 + 0.5*sin(dot(wP.xz, fd)*0.4 - time*(1.2+fs*1.5));
        col = mix(col, vec3(0.75,0.85,0.92), streak*clamp(fs*0.25,0.0,0.18));
    }
    // shore foam where water thins out — a soft wet rim so the stepped edge reads
    // as a shoreline, not a hard cut
    float foam = smoothstep(0.8, 0.0, wD);
    col = mix(col, vec3(0.85,0.92,0.95), foam*0.45);
    // DEPTH via transparency: shallow water is see-through (bottom shows -> reads
    // shallow), deep water opaque. Smooth ramp on a smoothed depth = no panes.
    float alpha = mix(0.42, 0.93, smoothstep(0.15, 4.5, wD));
    finalColor = vec4(col, alpha);
}`

Render :: struct {
	terr:         rl.Shader,
	terr_mat:     rl.Material,
	l_ldir, l_sun, l_sky, l_grd, l_fog, l_view: c.int,
	water:        rl.Shader,
	water_mat:    rl.Material,
	w_time, w_view, w_ldir, w_sun, w_sky: c.int,
}

render_init :: proc() -> Render {
	r: Render
	r.terr = rl.LoadShaderFromMemory(TERR_VS, TERR_FS)
	r.l_ldir = rl.GetShaderLocation(r.terr, "lightDir")
	r.l_sun = rl.GetShaderLocation(r.terr, "sunColor")
	r.l_sky = rl.GetShaderLocation(r.terr, "skyAmbient")
	r.l_grd = rl.GetShaderLocation(r.terr, "groundAmbient")
	r.l_fog = rl.GetShaderLocation(r.terr, "fogColor")
	r.l_view = rl.GetShaderLocation(r.terr, "viewPos")
	r.terr_mat = rl.LoadMaterialDefault()
	r.terr_mat.shader = r.terr

	r.water = rl.LoadShaderFromMemory(WATER_VS, WATER_FS)
	r.w_time = rl.GetShaderLocation(r.water, "time")
	r.w_view = rl.GetShaderLocation(r.water, "viewPos")
	r.w_ldir = rl.GetShaderLocation(r.water, "lightDir")
	r.w_sun = rl.GetShaderLocation(r.water, "sunColor")
	r.w_sky = rl.GetShaderLocation(r.water, "skyColor")
	r.water_mat = rl.LoadMaterialDefault()
	r.water_mat.shader = r.water
	return r
}

render_destroy :: proc(r: ^Render) {
	rl.UnloadShader(r.terr)
	rl.UnloadShader(r.water)
}

// Derived lighting from the climate (sun by day, moon by night).
Lighting :: struct {
	light_dir: rl.Vector3,
	sun_color: rl.Vector3,
	sky_amb:   rl.Vector3,
	grd_amb:   rl.Vector3,
	sky:       rl.Vector3,
}

lighting_of :: proc(cl: sim.Climate) -> Lighting {
	l: Lighting
	amb_i := 0.16 + 0.32 * cl.sun_h
	moon_amb := 0.12 * clamp(cl.moon.y, 0, 1) * cl.night_f
	l.sky_amb = rl.Vector3{0.45, 0.55, 0.75} * amb_i + rl.Vector3{0.34, 0.42, 0.66} * moon_amb
	l.grd_amb = rl.Vector3{0.40, 0.34, 0.26} * amb_i + rl.Vector3{0.20, 0.24, 0.36} * moon_amb
	if cl.sun.y > -0.06 {
		l.light_dir = -cl.sun
		l.sun_color = rl.Vector3{1.0, 0.95, 0.85} * (0.12 + 1.05 * cl.sun_h)
	} else {
		l.light_dir = -cl.moon
		l.sun_color = rl.Vector3{0.45, 0.55, 0.85} * (0.34 * clamp(cl.moon.y, 0, 1) * cl.night_f)
	}
	day := rl.Vector3{0.529, 0.745, 0.922}
	night := rl.Vector3{0.047, 0.055, 0.118}
	l.sky = night + (day - night) * cl.day_t
	return l
}

render_update :: proc(r: Render, cl: sim.Climate, view: rl.Vector3, time: f32) {
	l := lighting_of(cl)
	ld := l.light_dir;sc := l.sun_color;sa := l.sky_amb;ga := l.grd_amb;fg := l.sky;vp := view
	rl.SetShaderValue(r.terr, r.l_ldir, &ld, .VEC3)
	rl.SetShaderValue(r.terr, r.l_sun, &sc, .VEC3)
	rl.SetShaderValue(r.terr, r.l_sky, &sa, .VEC3)
	rl.SetShaderValue(r.terr, r.l_grd, &ga, .VEC3)
	rl.SetShaderValue(r.terr, r.l_fog, &fg, .VEC3)
	rl.SetShaderValue(r.terr, r.l_view, &vp, .VEC3)

	t := time;sk := l.sky
	rl.SetShaderValue(r.water, r.w_time, &t, .FLOAT)
	rl.SetShaderValue(r.water, r.w_view, &vp, .VEC3)
	rl.SetShaderValue(r.water, r.w_ldir, &ld, .VEC3)
	rl.SetShaderValue(r.water, r.w_sun, &sc, .VEC3)
	rl.SetShaderValue(r.water, r.w_sky, &sk, .VEC3)
}

sky_rgba :: proc(cl: sim.Climate) -> rl.Color {
	l := lighting_of(cl)
	return {u8(l.sky.x * 255), u8(l.sky.y * 255), u8(l.sky.z * 255), 255}
}
