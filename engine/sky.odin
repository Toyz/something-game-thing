package engine

// Procedural sky dome: a big sphere centred on the camera, drawn first with
// depth-writes and back-face culling off so it sits behind everything. Its
// shader paints a horizon->zenith gradient that crossfades day<->night, a warm
// sunrise/sunset glow around the sun, and a twinkling procedural starfield that
// fades in after dusk.

import "core:c"
import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

SKY_VS: cstring : `#version 330
in vec3 vertexPosition;
uniform mat4 mvp;
out vec3 dir;
void main() {
    dir = vertexPosition;                 // unit-sphere position == view direction
    gl_Position = mvp * vec4(vertexPosition, 1.0);
}
`

SKY_FS: cstring : `#version 330
in vec3 dir;
uniform vec3 sunDir;   // direction TO the sun
uniform float dayT;    // 0 night .. 1 day
uniform float nightF;  // 0 day .. 1 night (star visibility)
uniform float time;
out vec4 finalColor;

float hash13(vec3 p) {
    p = fract(p * 0.1031);
    p += dot(p, p.zyx + 31.32);
    return fract((p.x + p.y) * p.z);
}

// smooth trilinear value noise + fbm -> cloudy nebula with no blocky cells
float vnoise(vec3 p) {
    vec3 i = floor(p);
    vec3 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float n000 = hash13(i + vec3(0, 0, 0));
    float n100 = hash13(i + vec3(1, 0, 0));
    float n010 = hash13(i + vec3(0, 1, 0));
    float n110 = hash13(i + vec3(1, 1, 0));
    float n001 = hash13(i + vec3(0, 0, 1));
    float n101 = hash13(i + vec3(1, 0, 1));
    float n011 = hash13(i + vec3(0, 1, 1));
    float n111 = hash13(i + vec3(1, 1, 1));
    return mix(mix(mix(n000, n100, f.x), mix(n010, n110, f.x), f.y),
               mix(mix(n001, n101, f.x), mix(n011, n111, f.x), f.y), f.z);
}

float fbm(vec3 p) {
    float v = 0.0, a = 0.5;
    for (int i = 0; i < 4; i++) {
        v += a * vnoise(p);
        p *= 2.02;
        a *= 0.5;
    }
    return v;
}

// Sparse twinkling points of varied size scattered over the sky sphere.
float starField(vec3 d) {
    vec3 p = d * 240.0;
    vec3 cell = floor(p);
    float h = hash13(cell);
    if (h < 0.965) return 0.0;                         // ~3.5% of cells hold a star
    vec3 sp = vec3(hash13(cell + 1.7), hash13(cell + 4.3), hash13(cell + 9.1));
    float dd = length(fract(p) - sp);
    float sz = 0.06 + 0.16 * hash13(cell + 3.3);       // varied star size
    float b = smoothstep(sz, 0.0, dd);
    // per-star phase + speed (full-range hash) so they twinkle independently
    float tw = hash13(cell + 12.9);
    b *= 0.55 + 0.45 * sin(time * (1.3 + tw * 2.4) + tw * 62.83);
    float bright = (h - 0.965) / 0.035;                // 0..1
    return b * bright * (0.7 + bright * 1.6);           // bigger stars burn brighter
}

void main() {
    vec3 d = normalize(dir);
    float up = clamp(d.y, 0.0, 1.0);

    vec3 zenithDay   = vec3(0.20, 0.44, 0.82);
    vec3 horizonDay  = vec3(0.66, 0.80, 0.92);
    vec3 zenithNight = vec3(0.01, 0.02, 0.06);
    vec3 horizonNite = vec3(0.04, 0.05, 0.13);

    vec3 zen = mix(zenithNight, zenithDay, dayT);
    vec3 hor = mix(horizonNite, horizonDay, dayT);
    vec3 col = mix(hor, zen, pow(up, 0.45));

    float sunAmt = max(dot(d, sunDir), 0.0);
    // warm glow around the sun, strongest at sunrise/sunset (low sun)
    col += vec3(1.0, 0.45, 0.18) * pow(sunAmt, 6.0) * (1.0 - dayT) * (1.0 - nightF) * 1.3;
    // tight bright halo by day
    col += vec3(1.0, 0.96, 0.82) * pow(sunAmt, 80.0) * dayT * 0.7;

    // Milky Way: a soft cloudy nebula band (fbm, so smooth wisps, not blocks)
    vec3 bandN = normalize(vec3(0.36, 0.58, 0.73));
    float bandMask = smoothstep(0.36, 0.0, abs(dot(d, bandN)));
    float cloud = fbm(d * 4.0);
    float hue = fbm(d * 7.0 + 11.3);
    float band = bandMask * smoothstep(0.25, 0.85, cloud);   // wispy, broken-up band
    vec3 nebula = mix(vec3(0.09, 0.05, 0.18), vec3(0.05, 0.13, 0.21), hue); // purple<->teal
    col += nebula * band * nightF * 1.1;

    // stars, denser along the band and higher in the sky, only at night
    float stars = starField(d) * nightF * smoothstep(-0.02, 0.25, d.y) * (1.0 + band * 1.5);
    col += (vec3(0.9, 0.93, 1.0) + nebula * 3.0 * band) * stars;

    // dither to break up 8-bit gradient banding
    col += (hash13(d * 977.0) - 0.5) * (1.5 / 255.0);
    finalColor = vec4(col, 1.0);
}
`

Sky :: struct {
	mesh:      rl.Mesh,
	material:  rl.Material,
	shader:    rl.Shader,
	loc_sun:   c.int,
	loc_day:   c.int,
	loc_night: c.int,
	loc_time:  c.int,
}

init_sky :: proc() -> Sky {
	s: Sky
	s.shader = rl.LoadShaderFromMemory(SKY_VS, SKY_FS)
	s.loc_sun = rl.GetShaderLocation(s.shader, "sunDir")
	s.loc_day = rl.GetShaderLocation(s.shader, "dayT")
	s.loc_night = rl.GetShaderLocation(s.shader, "nightF")
	s.loc_time = rl.GetShaderLocation(s.shader, "time")
	s.mesh = rl.GenMeshSphere(1.0, 32, 64) // higher-res dome -> smoother gradient
	s.material = rl.LoadMaterialDefault()
	s.material.shader = s.shader
	return s
}

draw_sky :: proc(s: Sky, cam_pos, sun_dir: rl.Vector3, day_t, night_f, time: f32) {
	sd := sun_dir
	dt := day_t
	nf := night_f
	t := time
	rl.SetShaderValue(s.shader, s.loc_sun, &sd, .VEC3)
	rl.SetShaderValue(s.shader, s.loc_day, &dt, .FLOAT)
	rl.SetShaderValue(s.shader, s.loc_night, &nf, .FLOAT)
	rl.SetShaderValue(s.shader, s.loc_time, &t, .FLOAT)

	rlgl.DisableBackfaceCulling() // we're inside the sphere
	rlgl.DisableDepthMask()       // sky sits behind everything
	m := rl.MatrixTranslate(cam_pos.x, cam_pos.y, cam_pos.z) * rl.MatrixScale(900, 900, 900)
	rl.DrawMesh(s.mesh, s.material, m)
	rlgl.EnableDepthMask()
	rlgl.EnableBackfaceCulling()
}

// Sun and moon as bright unlit discs opposite each other, riding the day/night
// direction far out in the sky (unfogged, so they read as sky bodies).
draw_sky_bodies :: proc(cam_pos, sun_dir: rl.Vector3, sun_h: f32) {
	sun_pos := cam_pos + sun_dir * 700
	moon_pos := cam_pos - sun_dir * 700
	sun_col := rl.Color{255, u8(220 + int(30 * sun_h)), u8(150 + int(80 * sun_h)), 255}
	rl.DrawSphere(sun_pos, 34, sun_col)
	rl.DrawSphere(moon_pos, 22, rl.Color{205, 210, 225, 255})
}

destroy_sky :: proc(s: Sky) {
	rl.UnloadMesh(s.mesh)
	rl.UnloadShader(s.shader)
}
