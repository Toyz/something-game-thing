package engine

// Volumetric clouds. A dome centred on the camera raymarches a cloud slab
// (between two altitudes) per view direction, sampling 3D FBM noise for density,
// with a short secondary march toward the sun for self-shadowing. Drawn after
// the sky dome but before the terrain (depth-writes off) so mountains occlude
// it, alpha-blended over the sky. Drifts with time (wind) and is lit by the
// day/night sun.

import "core:c"
import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

CLOUD_VS: cstring : `#version 330
in vec3 vertexPosition;
uniform mat4 mvp;
out vec3 dir;
void main() {
    dir = vertexPosition;
    gl_Position = mvp * vec4(vertexPosition, 1.0);
}
`

CLOUD_FS: cstring : `#version 330
in vec3 dir;
uniform vec3 camPos;
uniform vec3 sunDir;   // direction TO the sun
uniform float dayT;    // 0 night .. 1 day
uniform float time;
uniform vec2 windDir;  // prevailing wind (shared engine wind)
uniform float windStr; // wind strength -> drift speed
uniform float wetness; // storm intensity -> thicker, darker overcast
uniform float nightF;  // 0 day .. 1 night -> moonlit cool + dim clouds
out vec4 finalColor;

float hash13(vec3 p) {
    p = fract(p * 0.1031);
    p += dot(p, p.zyx + 31.32);
    return fract((p.x + p.y) * p.z);
}
float vnoise(vec3 p) {
    vec3 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float n000 = hash13(i + vec3(0,0,0)), n100 = hash13(i + vec3(1,0,0));
    float n010 = hash13(i + vec3(0,1,0)), n110 = hash13(i + vec3(1,1,0));
    float n001 = hash13(i + vec3(0,0,1)), n101 = hash13(i + vec3(1,0,1));
    float n011 = hash13(i + vec3(0,1,1)), n111 = hash13(i + vec3(1,1,1));
    return mix(mix(mix(n000,n100,f.x), mix(n010,n110,f.x), f.y),
               mix(mix(n001,n101,f.x), mix(n011,n111,f.x), f.y), f.z);
}
float fbm(vec3 p) {
    float v = 0.0, a = 0.5;
    for (int i = 0; i < 4; i++) { v += a * vnoise(p); p *= 2.03; a *= 0.5; }
    return v;
}

const float Y0 = 130.0;   // cloud slab bottom
const float Y1 = 205.0;   // cloud slab top

float density(vec3 p) {
    vec3 q = p * 0.0055;
    q.xz += windDir * (time * 0.02 * (0.4 + windStr)); // slow drift along the wind
    q.y  += time * 0.006;                              // gentle rise -> shapes evolve/billow slowly
    // slow domain warp so clouds grow/shrink organically instead of rigidly sliding
    q += 0.16 * vec3(fbm(q * 0.6 + time * 0.004), 0.0, fbm(q * 0.6 + 4.7));
    float f = fbm(q);
    float h = clamp((p.y - Y0) / (Y1 - Y0), 0.0, 1.0);
    float shape = smoothstep(0.0, 0.25, h) * smoothstep(1.0, 0.55, h); // rounded top/bottom
    // storms drop the coverage threshold hard and boost density, so the sky
    // fills in to a solid overcast the rain can fall from (no blue gaps).
    float thresh = mix(0.52, 0.04, wetness);
    float amt = mix(2.2, 6.0, wetness);
    return clamp((f - thresh) * amt * shape - 0.05, 0.0, 1.0);
}

void main() {
    vec3 rd = normalize(dir);
    finalColor = vec4(0.0);
    if (rd.y < 0.03) discard;                   // horizon / below -> no cloud layer

    float t0 = max((Y0 - camPos.y) / rd.y, 0.0);
    float t1 = (Y1 - camPos.y) / rd.y;
    if (t1 <= t0) discard;

    const int STEPS = 20;
    float dt = (t1 - t0) / float(STEPS);
    float jit = hash13(vec3(gl_FragCoord.xy, floor(time * 60.0))); // jitter kills step banding
    float start = t0 + jit * dt;
    vec3 sunC = mix(vec3(1.0, 0.68, 0.45), vec3(1.0, 0.98, 0.92), dayT); // warm low sun
    vec3 ambC = mix(vec3(0.24, 0.28, 0.42), vec3(0.78, 0.83, 0.94), dayT);
    // storms: darken + desaturate toward heavy grey thunderheads
    sunC *= 1.0 - 0.65 * wetness;
    ambC = mix(ambC, vec3(0.34, 0.36, 0.40), 0.7 * wetness);
    // night: the sun is gone — clouds are lit dim + cool by the moon, not sunset-pink
    sunC = mix(sunC, vec3(0.32, 0.42, 0.64), nightF);
    ambC = mix(ambC, vec3(0.06, 0.09, 0.17), nightF);

    float trans = 1.0;
    vec3 col = vec3(0.0);
    for (int i = 0; i < STEPS; i++) {
        vec3 sp = camPos + rd * (start + dt * float(i));
        float d = density(sp);
        if (d > 0.01) {
            // short march toward the sun for self-shadowing
            float ld = density(sp + sunDir * 8.0) + density(sp + sunDir * 18.0) * 0.5;
            float sun = exp(-ld * 0.9);
            vec3 c = ambC + sunC * sun;
            float a = d * dt * 0.05;
            col += trans * c * a * 1.25;
            trans *= exp(-a * 3.0);
            if (trans < 0.02) break;
        }
    }
    float alpha = 1.0 - trans;
    alpha *= smoothstep(0.03, 0.18, rd.y);       // fade into the horizon
    if (alpha < 0.003) discard;
    finalColor = vec4(col / alpha, alpha);        // un-premultiply for alpha blend
}
`

Clouds :: struct {
	mesh:     rl.Mesh,
	material: rl.Material,
	shader:   rl.Shader,
	loc_cam:  c.int,
	loc_sun:  c.int,
	loc_day:  c.int,
	loc_time:    c.int,
	loc_wind:    c.int,
	loc_windstr: c.int,
	loc_wet:     c.int,
	loc_night:   c.int,
}

init_clouds :: proc() -> Clouds {
	cl: Clouds
	cl.shader = rl.LoadShaderFromMemory(CLOUD_VS, CLOUD_FS)
	cl.loc_cam = rl.GetShaderLocation(cl.shader, "camPos")
	cl.loc_sun = rl.GetShaderLocation(cl.shader, "sunDir")
	cl.loc_day = rl.GetShaderLocation(cl.shader, "dayT")
	cl.loc_time = rl.GetShaderLocation(cl.shader, "time")
	cl.loc_wind = rl.GetShaderLocation(cl.shader, "windDir")
	cl.loc_windstr = rl.GetShaderLocation(cl.shader, "windStr")
	cl.loc_wet = rl.GetShaderLocation(cl.shader, "wetness")
	cl.loc_night = rl.GetShaderLocation(cl.shader, "nightF")
	cl.mesh = rl.GenMeshSphere(1.0, 16, 32)
	cl.material = rl.LoadMaterialDefault()
	cl.material.shader = cl.shader
	return cl
}

draw_clouds :: proc(cl: Clouds, cam_pos, sun_dir: rl.Vector3, day_t, time: f32, wind_dir: rl.Vector2, wind_strength, wetness, night_f: f32) {
	cp := cam_pos
	sd := sun_dir
	dt := day_t
	t := time
	wd := wind_dir
	ws := wind_strength
	wet := wetness
	nf := night_f
	rl.SetShaderValue(cl.shader, cl.loc_cam, &cp, .VEC3)
	rl.SetShaderValue(cl.shader, cl.loc_sun, &sd, .VEC3)
	rl.SetShaderValue(cl.shader, cl.loc_day, &dt, .FLOAT)
	rl.SetShaderValue(cl.shader, cl.loc_time, &t, .FLOAT)
	rl.SetShaderValue(cl.shader, cl.loc_wind, &wd, .VEC2)
	rl.SetShaderValue(cl.shader, cl.loc_windstr, &ws, .FLOAT)
	rl.SetShaderValue(cl.shader, cl.loc_wet, &wet, .FLOAT)
	rl.SetShaderValue(cl.shader, cl.loc_night, &nf, .FLOAT)

	rlgl.DisableBackfaceCulling()
	rlgl.DisableDepthMask()
	rl.BeginBlendMode(.ALPHA)
	m := rl.MatrixTranslate(cam_pos.x, cam_pos.y, cam_pos.z) * rl.MatrixScale(900, 900, 900)
	rl.DrawMesh(cl.mesh, cl.material, m)
	rl.EndBlendMode()
	rlgl.EnableDepthMask()
	rlgl.EnableBackfaceCulling()
}

destroy_clouds :: proc(cl: Clouds) {
	rl.UnloadMesh(cl.mesh)
	rl.UnloadShader(cl.shader)
}
