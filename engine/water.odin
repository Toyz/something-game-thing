package engine

// Water renderer. Owns the ocean shader + material and pushes its uniforms; the
// game builds the per-chunk water meshes (depth baked into texcoord.x) and draws
// them with `water.material`. Sea level is 0 in the shader's space.
//
//   * spectrum of 12 Gerstner waves (dispersion-correct, calm in shallows),
//   * high-frequency detail normals -> sun glitter,
//   * subsurface scatter, Schlick fresnel sky reflection, Jacobian foam.

import "core:c"
import rl "vendor:raylib"

WATER_VS: cstring : `#version 330
in vec3 vertexPosition;   // world XZ, y = sea level
in vec2 vertexTexCoord;   // .x = still-water depth (sea level - terrain height)
uniform mat4 mvp;
uniform float time;
uniform float waveScale;
uniform float tide;
uniform vec2 windDir;
out vec3 worldPos;
out vec3 waveNormal;
out float vDepth;
out float vWaveH;
out float vFoam;

void gerstner(vec2 xz, vec2 dir, float Q, float L, float A, float t,
              inout vec3 disp, inout vec3 nrm, inout float jac) {
    float k = 6.28318 / L;
    float w = sqrt(9.8 * k) * 0.26;        // deep-water dispersion, calmed & slowed for weight
    float ph = k * dot(dir, xz) + w * t;
    float c = cos(ph), s = sin(ph);
    disp.x += Q * A * dir.x * c;
    disp.z += Q * A * dir.y * c;
    disp.y += A * s;
    float kA = k * A;
    nrm.x -= dir.x * kA * c;
    nrm.z -= dir.y * kA * c;
    nrm.y -= Q * kA * s;
    jac += Q * kA * s;
}

void main() {
    vec2 xz = vertexPosition.xz;
    float depth = vertexTexCoord.x + tide;
    // Waves only build up in deep water; shallow/enclosed water (lakes, coasts)
    // stays calm and flat so it never heaves above or below the ground.
    float shallow = smoothstep(2.0, 12.0, depth);

    float wa = atan(windDir.y, windDir.x);
    vec3 disp = vec3(0.0);
    vec3 nrm = vec3(0.0, 1.0, 0.0);
    float jac = 0.0;
    for (int i = 0; i < 12; i++) {
        float fi = float(i);
        float L = 105.0 * pow(0.70, fi);
        float rnd = fract(sin(fi * 127.1) * 43758.5453);
        float ang = wa + (rnd * 2.0 - 1.0) * (0.22 + fi * 0.09);
        vec2 dir = vec2(cos(ang), sin(ang));
        float A = 0.62 * pow(0.79, fi);
        float Q = 0.72 * pow(0.90, fi);
        gerstner(xz, dir, Q, L, A, time, disp, nrm, jac);
    }
    disp *= shallow * waveScale;
    disp.y = max(disp.y, -depth + 0.08);
    nrm = normalize(mix(vec3(0.0, 1.0, 0.0), nrm, shallow));

    // base height comes from the vertex (sea verts sit at 0; river verts at their
    // channel height), so the same water surface renders sea AND rivers
    vec3 p = vec3(xz.x + disp.x, vertexPosition.y + disp.y, xz.y + disp.z);
    worldPos = p;
    waveNormal = nrm;
    vDepth = depth;
    vWaveH = disp.y;
    vFoam = clamp(jac * shallow * waveScale - 0.30, 0.0, 1.0);
    gl_Position = mvp * vec4(p, 1.0);
}
`

WATER_FS: cstring : `#version 330
in vec3 worldPos;
in vec3 waveNormal;
in float vDepth;
in float vWaveH;
in float vFoam;
uniform float time;
uniform vec3 lightDir;
uniform vec3 viewPos;
uniform vec3 deepColor;
uniform vec3 shallowColor;
uniform vec3 skyColor;
uniform vec3 sunColor;
uniform float wetness;   // rain intensity -> ripples stippling the surface
uniform vec2 windDir;    // shared wind (drifts the ripple field with the storm)
out vec4 finalColor;

float rhash(vec2 p) { p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }

// Rain ripples: a grid of cells, each spawning expanding-ring drops with hashed
// phases, summed into a slope (normal perturbation). Reads as rain stippling water.
// The grid drifts along the wind so the ripples move with the same storm that
// drives the rain particles.
vec3 rainRipples(vec2 p, float t) {
    p += windDir * (t * 0.5);
    vec2 slope = vec2(0.0);
    for (int i = 0; i < 2; i++) {
        vec2 gp = p * (0.9 + float(i) * 0.7) + float(i) * 11.3;
        vec2 cell = floor(gp);
        vec2 f = fract(gp) - 0.5;
        float r = length(f) + 1e-4;
        float phase = rhash(cell + float(i) * 17.0);
        float life = fract(t * 0.9 + phase);              // 0..1 ring age
        float ring = sin((r - life) * 42.0) * exp(-r * 5.0) * (1.0 - life);
        slope += (f / r) * ring;
    }
    return vec3(-slope.x, 0.0, -slope.y);
}

vec3 detailNormal(vec2 p, float t) {
    vec2 slope = vec2(0.0);
    for (int i = 0; i < 5; i++) {
        float fi = float(i);
        float L = 5.5 * pow(0.68, fi);
        float k = 6.28318 / L;
        float a = fi * 2.399 + 0.7;
        vec2 dir = vec2(cos(a), sin(a));
        float w = sqrt(9.8 * k) * 0.22;
        float amp = 0.05 * pow(0.75, fi);
        float ph = k * dot(dir, p) + w * t;
        slope += dir * (k * amp * cos(ph));
    }
    return normalize(vec3(-slope.x, 1.0, -slope.y));
}

void main() {
    if (vDepth <= 0.03) discard;

    vec3 dN = detailNormal(worldPos.xz, time);
    vec3 N = normalize(waveNormal + vec3(dN.x, 0.0, dN.z) * 1.2);
    if (wetness > 0.001) {
        vec3 rr = rainRipples(worldPos.xz, time);
        N = normalize(N + rr * wetness * 0.9); // rain stipples/ripples the surface (gentle)
    }
    vec3 V = normalize(viewPos - worldPos);
    vec3 L = -normalize(lightDir);

    float fres = 0.02 + 0.98 * pow(1.0 - max(dot(N, V), 0.0), 5.0);
    vec3 Rv = reflect(-V, N);
    vec3 sky = skyColor * (0.6 + 0.4 * clamp(Rv.y, 0.0, 1.0));

    vec3 body = mix(shallowColor, deepColor, clamp(vDepth / 3.5, 0.0, 1.0));
    float sss = pow(max(dot(V, -L), 0.0), 3.0) * clamp(vWaveH * 0.5, 0.0, 1.0);
    body += vec3(0.10, 0.34, 0.28) * sss;
    body *= (0.5 + 0.5 * max(dot(N, L), 0.0));

    float spec = pow(max(dot(reflect(-L, N), V), 0.0), 300.0);
    vec3 glitter = sunColor * spec * 3.0;

    // breaking shore waves: a foam band rolls up the beach and recedes (its depth
    // oscillates), plus a constant wash right at the waterline. Only in the shallows.
    float phase = time * 0.6 - worldPos.x * 0.025 + worldPos.z * 0.02;
    float roll = 0.5 + 0.5 * sin(phase);
    float band = mix(0.25, 1.15, roll);
    float wave = exp(-pow((vDepth - band) / 0.22, 2.0));
    float wash = smoothstep(0.30, 0.0, vDepth);
    float shore = max(wave, wash) * smoothstep(1.5, 0.15, vDepth);
    float foam = clamp(max(vFoam, shore), 0.0, 1.0);

    vec3 col = mix(body, sky, clamp(fres, 0.0, 0.72));
    col += glitter;

    // wind-driven surface CURRENT: faint foam streaks stretched along the wind and
    // scrolling downwind, so the water reads as flowing rather than rippling in place
    vec2 fl = normalize(windDir + vec2(1e-4, 0.0));
    vec2 pr = vec2(-fl.y, fl.x);
    float al = dot(worldPos.xz, fl) - time * 1.1;   // scroll downwind
    float ac = dot(worldPos.xz, pr);
    float cur = sin(ac * 0.5 + sin(al * 0.13) * 3.0) + 0.5 * sin(ac * 1.0 + sin(al * 0.22) * 2.0);
    float current = smoothstep(0.9, 1.7, cur) * 0.05 * clamp(vDepth, 0.0, 1.0);
    col += current;

    col = mix(col, vec3(0.95, 0.98, 1.0), foam);

    float waterline = smoothstep(0.0, 0.35, vDepth);
    float alpha = mix(0.86, 0.98, clamp(vDepth / 4.0, 0.0, 1.0)) * waterline;
    finalColor = vec4(col, max(alpha, foam));
}
`

Water :: struct {
	shader:         rl.Shader,
	material:       rl.Material,
	loc_time:       c.int,
	loc_wave_scale: c.int,
	loc_tide:       c.int,
	loc_wind:       c.int,
	loc_light_dir:  c.int,
	loc_view:       c.int,
	loc_deep:       c.int,
	loc_shallow:    c.int,
	loc_sky:        c.int,
	loc_sun_color:  c.int,
	loc_wetness:    c.int,
}

init_water :: proc() -> Water {
	wt: Water
	wt.shader = rl.LoadShaderFromMemory(WATER_VS, WATER_FS)
	wt.loc_time = rl.GetShaderLocation(wt.shader, "time")
	wt.loc_wave_scale = rl.GetShaderLocation(wt.shader, "waveScale")
	wt.loc_tide = rl.GetShaderLocation(wt.shader, "tide")
	wt.loc_wind = rl.GetShaderLocation(wt.shader, "windDir")
	wt.loc_light_dir = rl.GetShaderLocation(wt.shader, "lightDir")
	wt.loc_view = rl.GetShaderLocation(wt.shader, "viewPos")
	wt.loc_deep = rl.GetShaderLocation(wt.shader, "deepColor")
	wt.loc_shallow = rl.GetShaderLocation(wt.shader, "shallowColor")
	wt.loc_sky = rl.GetShaderLocation(wt.shader, "skyColor")
	wt.loc_sun_color = rl.GetShaderLocation(wt.shader, "sunColor")
	wt.loc_wetness = rl.GetShaderLocation(wt.shader, "wetness")
	wt.material = rl.LoadMaterialDefault()
	wt.material.shader = wt.shader
	return wt
}

// Push the water uniforms for this frame. The game then draws its chunk water
// meshes with wt.material (inside an alpha blend).
water_update :: proc(
	wt: Water,
	time: f32,
	light_dir, view_pos, sky, sun_color: rl.Vector3,
	wave_scale, tide: f32,
	wind_dir: rl.Vector2,
	wetness: f32,
) {
	t := time
	ws := wave_scale
	td := tide
	wd := wind_dir
	ld := light_dir
	vp := view_pos
	skc := sky
	sc := sun_color
	wet := wetness
	deep := rl.Vector3{0.03, 0.11, 0.22}
	shallow := rl.Vector3{0.13, 0.40, 0.52}
	rl.SetShaderValue(wt.shader, wt.loc_time, &t, .FLOAT)
	rl.SetShaderValue(wt.shader, wt.loc_wave_scale, &ws, .FLOAT)
	rl.SetShaderValue(wt.shader, wt.loc_tide, &td, .FLOAT)
	rl.SetShaderValue(wt.shader, wt.loc_wind, &wd, .VEC2)
	rl.SetShaderValue(wt.shader, wt.loc_light_dir, &ld, .VEC3)
	rl.SetShaderValue(wt.shader, wt.loc_view, &vp, .VEC3)
	rl.SetShaderValue(wt.shader, wt.loc_deep, &deep, .VEC3)
	rl.SetShaderValue(wt.shader, wt.loc_shallow, &shallow, .VEC3)
	rl.SetShaderValue(wt.shader, wt.loc_sky, &skc, .VEC3)
	rl.SetShaderValue(wt.shader, wt.loc_sun_color, &sc, .VEC3)
	rl.SetShaderValue(wt.shader, wt.loc_wetness, &wet, .FLOAT)
}

destroy_water :: proc(wt: Water) {
	rl.UnloadShader(wt.shader)
}
