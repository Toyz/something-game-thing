package engine

// Grass renderer: a wind-animated, GPU-instanced tuft. The engine owns the tuft
// mesh, the wind shader + material and the uniform push; the game supplies the
// per-chunk instance transforms and does the draw loop. The wind is a small
// "engine": a prevailing bias + a position-dependent swirl + travelling gusts.

import "core:c"
import "core:math"
import rl "vendor:raylib"

BLADE_HEIGHT    :: f32(0.42)
BLADES_PER_TUFT :: 5

GRASS_VS: cstring : `#version 330
in vec3 vertexPosition;
in vec4 vertexColor;
in mat4 instanceTransform;      // per-instance placement (GPU instancing)
uniform mat4 mvp;               // view*projection (model is per-instance)
uniform float time;
uniform vec2 windBias;          // prevailing wind direction
uniform float windStrength;
out vec4 fragColor;
out vec3 fragPos;

vec2 windAt(vec2 p, float t) {
    // slow, gentle sway — gusts roll across over several seconds, not a fast jitter
    float a = sin(p.x * 0.018 + t * 0.16) + cos(p.y * 0.021 - t * 0.13);
    vec2 swirl = vec2(cos(a), sin(a));
    float gust = 0.5 + 0.5 * sin(p.x * 0.06 - p.y * 0.05 + t * 0.6);
    float ripple = 0.5 + 0.5 * sin(dot(p, vec2(0.4, 0.3)) - t * 1.1);
    return (windBias * 0.6 + swirl * 0.7) * gust * (0.35 + 0.65 * ripple);
}

void main() {
    vec4 wpos = instanceTransform * vec4(vertexPosition, 1.0);
    vec3 base = (instanceTransform * vec4(0.0, 0.0, 0.0, 1.0)).xyz;
    float bend = clamp(vertexPosition.y / 0.42, 0.0, 1.0);   // roots fixed, tips sway
    vec2 disp = windAt(base.xz, time) * windStrength * bend;
    wpos.x += disp.x;
    wpos.z += disp.y;
    fragColor = vertexColor;
    fragPos = wpos.xyz;
    gl_Position = mvp * wpos;
}
`

GRASS_FS: cstring : `#version 330
in vec4 fragColor;
in vec3 fragPos;
uniform vec3 lightDir;
uniform vec3 sunColor;   // directional light COLOUR+INTENSITY (same as the terrain)
uniform vec4 ambient;
uniform vec3 viewPos;
uniform vec3 fogColor;
uniform float fogDensity;
out vec4 finalColor;
void main() {
    // Light blades exactly like the terrain: ambient fill + the actual directional
    // light (sunColor carries intensity, so grass is dim at night, not glowing).
    float diff = max(-normalize(lightDir).y, 0.0);
    vec3 col = fragColor.rgb * (ambient.rgb + sunColor * diff);
    float dist = length(viewPos - fragPos);
    // dither-dissolve grass in near the draw edge so it fades in instead of
    // popping as a hard ring as you move
    float edge = 1.0 - smoothstep(120.0, 155.0, dist);
    if (edge < 0.999) {
        float dth = fract(sin(dot(floor(gl_FragCoord.xy), vec2(12.9898, 78.233))) * 43758.5453);
        if (dth > edge) discard;
    }
    float fog = clamp(1.0 - exp(-fogDensity * dist), 0.0, 1.0);
    col = mix(col, fogColor, fog);
    finalColor = vec4(col, 1.0);
}
`

Grass :: struct {
	mesh:            rl.Mesh,
	material:        rl.Material,
	shader:          rl.Shader,
	loc_time:        c.int,
	loc_wind:        c.int,
	loc_strength:    c.int,
	loc_light_dir:   c.int,
	loc_sun_color:   c.int,
	loc_ambient:     c.int,
	loc_view:        c.int,
	loc_fog_color:   c.int,
	loc_fog_density: c.int,
}

init_grass :: proc() -> Grass {
	g: Grass
	g.shader = rl.LoadShaderFromMemory(GRASS_VS, GRASS_FS)
	// Instancing: repoint the MODEL-matrix slot at the instanceTransform attribute.
	g.shader.locs[int(rl.ShaderLocationIndex.MATRIX_MODEL)] = rl.GetShaderLocationAttrib(g.shader, "instanceTransform")
	g.loc_time = rl.GetShaderLocation(g.shader, "time")
	g.loc_wind = rl.GetShaderLocation(g.shader, "windBias")
	g.loc_strength = rl.GetShaderLocation(g.shader, "windStrength")
	g.loc_light_dir = rl.GetShaderLocation(g.shader, "lightDir")
	g.loc_sun_color = rl.GetShaderLocation(g.shader, "sunColor")
	g.loc_ambient = rl.GetShaderLocation(g.shader, "ambient")
	g.loc_view = rl.GetShaderLocation(g.shader, "viewPos")
	g.loc_fog_color = rl.GetShaderLocation(g.shader, "fogColor")
	g.loc_fog_density = rl.GetShaderLocation(g.shader, "fogDensity")
	g.mesh = make_grass_mesh()
	g.material = rl.LoadMaterialDefault()
	g.material.shader = g.shader
	return g
}

// Push the grass uniforms for this frame. The game then draws its per-chunk
// instance arrays with rl.DrawMeshInstanced(g.mesh, g.material, ...).
grass_update :: proc(
	g: Grass,
	time: f32,
	wind_bias: rl.Vector2,
	wind_strength: f32,
	light_dir: rl.Vector3,
	ambient: rl.Vector4,
	view_pos, fog_color: rl.Vector3,
	fog_density: f32,
	sun_color: rl.Vector3,
) {
	t := time
	wb := wind_bias
	ws := wind_strength
	ld := light_dir
	amb := ambient
	vp := view_pos
	fc := fog_color
	fd := fog_density
	sc := sun_color
	rl.SetShaderValue(g.shader, g.loc_time, &t, .FLOAT)
	rl.SetShaderValue(g.shader, g.loc_wind, &wb, .VEC2)
	rl.SetShaderValue(g.shader, g.loc_strength, &ws, .FLOAT)
	rl.SetShaderValue(g.shader, g.loc_light_dir, &ld, .VEC3)
	rl.SetShaderValue(g.shader, g.loc_sun_color, &sc, .VEC3)
	rl.SetShaderValue(g.shader, g.loc_ambient, &amb, .VEC4)
	rl.SetShaderValue(g.shader, g.loc_view, &vp, .VEC3)
	rl.SetShaderValue(g.shader, g.loc_fog_color, &fc, .VEC3)
	rl.SetShaderValue(g.shader, g.loc_fog_density, &fd, .FLOAT)
}

destroy_grass :: proc(g: Grass) {
	rl.UnloadMesh(g.mesh)
	rl.UnloadShader(g.shader)
}

// ---- tuft mesh ------------------------------------------------------------

grass_lerp_color :: proc(a, b: rl.Color, t: f32) -> rl.Color {
	return {
		u8(f32(a[0]) + (f32(b[0]) - f32(a[0])) * t),
		u8(f32(a[1]) + (f32(b[1]) - f32(a[1])) * t),
		u8(f32(a[2]) + (f32(b[2]) - f32(a[2])) * t),
		255,
	}
}

grass_quad :: proc(mb: ^Mesh_Builder, a, b, c, d, n: rl.Vector3, ca, cb, cc, cd: rl.Color) {
	mb_vert(mb, a, n, ca);mb_vert(mb, b, n, cb);mb_vert(mb, c, n, cc)
	mb_vert(mb, a, n, ca);mb_vert(mb, c, n, cc);mb_vert(mb, d, n, cd)
	mb_vert(mb, a, n, ca);mb_vert(mb, c, n, cc);mb_vert(mb, b, n, cb) // back
	mb_vert(mb, a, n, ca);mb_vert(mb, d, n, cd);mb_vert(mb, c, n, cc)
}

// One curved, tapered blade that narrows to a point, rotated to `yaw`, leaning
// forward — built from stacked segments so it reads as a blade, not a rectangle.
grass_blade :: proc(mb: ^Mesh_Builder, yaw, lean: f32) {
	dir := rl.Vector3{math.cos(yaw), 0, math.sin(yaw)}
	perp := rl.Vector3{-math.sin(yaw), 0, math.cos(yaw)}
	up := rl.Vector3{0, 1, 0}
	n := up
	root := rl.Color{36, 80, 30, 255}
	tip := rl.Color{138, 194, 92, 255}

	ys := [5]f32{0.0, 0.35, 0.65, 0.86, 1.0}
	ws := [5]f32{0.032, 0.028, 0.020, 0.011, 0.0} // taper to a point at the tip

	L, R: [5]rl.Vector3
	C: [5]rl.Color
	for i in 0 ..< 5 {
		t := ys[i]
		fwd := lean * t * t
		center := dir * fwd + up * (BLADE_HEIGHT * t)
		L[i] = center - perp * ws[i]
		R[i] = center + perp * ws[i]
		C[i] = grass_lerp_color(root, tip, t)
	}
	for i in 0 ..< 4 {
		grass_quad(mb, L[i], R[i], R[i + 1], L[i + 1], n, C[i], C[i], C[i + 1], C[i + 1])
	}
}

make_grass_mesh :: proc() -> rl.Mesh {
	mb: Mesh_Builder
	defer mb_destroy(&mb)
	for i in 0 ..< BLADES_PER_TUFT {
		yaw := f32(i) / f32(BLADES_PER_TUFT) * math.PI
		lean := 0.05 + 0.035 * f32(i % 3)
		grass_blade(&mb, yaw, lean)
	}
	return mb_to_mesh(&mb)
}
