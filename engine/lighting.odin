package engine

// The terrain/prop lighting shader — the heart of the lighting engine:
//   * hemisphere ambient (cool sky light from above, warm ground bounce below),
//   * directional sun diffuse + Blinn-Phong specular,
//   * sun shadow mapping (PCF-filtered, see shadow.odin),
//   * up to 4 dynamic point lights with attenuation,
//   * exponential distance fog toward the sky.
// All of it is driven live from Odin each frame.

import "core:c"
import rl "vendor:raylib"

MAX_POINT_LIGHTS :: 4

Point_Light :: struct {
	pos:    rl.Vector3,
	color:  rl.Vector3,
	radius: f32,
}

LIGHTING_VS: cstring : `#version 330
in vec3 vertexPosition;
in vec3 vertexNormal;
in vec4 vertexColor;
in vec2 vertexTexCoord;   // .x = baked sky-light (1 open ground, ~0 deep cave)
uniform mat4 mvp;
uniform mat4 matModel;
uniform mat4 matNormal;
out vec3 fragNormal;
out vec4 fragColor;
out vec3 fragPos;
out float fragSky;
void main() {
    fragColor = vertexColor;
    fragNormal = normalize((matNormal * vec4(vertexNormal, 0.0)).xyz);
    fragPos = (matModel * vec4(vertexPosition, 1.0)).xyz;
    fragSky = vertexTexCoord.x;
    gl_Position = mvp * vec4(vertexPosition, 1.0);
}
`

LIGHTING_FS: cstring : `#version 330
in vec3 fragNormal;
in vec4 fragColor;
in vec3 fragPos;
in float fragSky;
uniform vec3 lightDir;
uniform vec3 skyAmbient;
uniform vec3 groundAmbient;
uniform vec3 sunColor;
uniform vec3 viewPos;
uniform vec3 fogColor;
uniform float fogDensity;
uniform mat4 lightVP;
uniform sampler2D shadowMap;
uniform int numLights;
uniform vec3 lightPos[4];
uniform vec3 lightCol[4];
uniform float lightRad[4];
uniform float wetness;   // precipitation intensity 0..1 (rain low, snow high)
uniform float time;
out vec4 finalColor;

const float SNOW_LO = 38.0; // below this elevation precip is rain
const float SNOW_HI = 46.0; // above this it is snow

float h21(vec2 p) { p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
float vn2(vec2 p) {
    vec2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(h21(i), h21(i + vec2(1,0)), f.x), mix(h21(i + vec2(0,1)), h21(i + vec2(1,1)), f.x), f.y);
}

float shadowFactor(vec3 N, vec3 L) {
    vec4 lc = lightVP * vec4(fragPos, 1.0);
    vec3 p = lc.xyz / lc.w;
    p = p * 0.5 + 0.5;
    if (p.z > 1.0 || p.x < 0.0 || p.x > 1.0 || p.y < 0.0 || p.y > 1.0) return 1.0; // outside map -> lit
    float bias = max(0.0025 * (1.0 - dot(N, L)), 0.0006);
    vec2 texel = 1.0 / vec2(textureSize(shadowMap, 0));
    float sh = 0.0;
    for (int x = -1; x <= 1; x++)
        for (int y = -1; y <= 1; y++)
            sh += (p.z - bias > texture(shadowMap, p.xy + vec2(x, y) * texel).r) ? 1.0 : 0.0;
    return 1.0 - (sh / 9.0) * 0.72;   // fully shadowed -> ~28% brightness
}

void main() {
    vec3 N = normalize(fragNormal);
    vec3 L = -normalize(lightDir);
    float ndl = max(dot(N, L), 0.0);
    float shadow = shadowFactor(N, L);

    // sky-light darkens caves: no sun underground, only a faint ambient floor —
    // caves are lit by point lights (the lantern).
    float sky = clamp(fragSky, 0.0, 1.0);
    vec3 ambient = mix(groundAmbient, skyAmbient, 0.5 + 0.5 * N.y) * (0.08 + 0.92 * sky);
    vec3 diffuse = sunColor * ndl * shadow * sky;

    vec3 V = normalize(viewPos - fragPos);
    vec3 H = normalize(L + V);
    float spec = pow(max(dot(N, H), 0.0), 24.0) * ndl * shadow * 0.12 * sky; // Blinn-Phong

    vec3 col = fragColor.rgb * (ambient + diffuse) + sunColor * spec;

    for (int i = 0; i < numLights; i++) {
        vec3 dl = lightPos[i] - fragPos;
        float dist = length(dl);
        float att = clamp(1.0 - dist / lightRad[i], 0.0, 1.0);
        att *= att;
        col += fragColor.rgb * lightCol[i] * max(dot(N, normalize(dl)), 0.0) * att;
    }

    // ---- precipitation on the ground, split by ELEVATION: warm lowlands get
    // rain (wet + reflective puddles), cold highlands get snow. Outdoors only.
    float precip = wetness * sky;
    float snowFrac = smoothstep(SNOW_LO, SNOW_HI, fragPos.y);
    float wet = precip * (1.0 - snowFrac);
    if (wet > 0.001) {
        col *= mix(1.0, 0.76, wet);                    // wet ground darkens

        vec2 pw = fragPos.xz;
        float flatness = smoothstep(0.74, 0.92, N.y);  // puddles on near-flat ground
        float lowspot = smoothstep(0.50, 0.74, vn2(pw * 0.10)); // patchy low spots
        float puddle = flatness * lowspot * smoothstep(0.2, 0.7, wet);
        if (puddle > 0.001) {
            // A smooth reflective sheet (near-flat normal) with GENTLE sine ripples —
            // NOT a noise gradient, so the reflection stays coherent instead of
            // speckling. Reflects the (overcast) sky via fresnel; soft sun glint.
            vec3 PN = normalize(vec3(
                0.05 * sin(pw.x * 2.2 + time * 2.0) + 0.04 * sin(pw.y * 3.1 - time * 1.6),
                1.0,
                0.05 * sin(pw.y * 2.4 - time * 1.8) + 0.04 * sin(pw.x * 3.3 + time * 1.4)));
            float fres = 0.05 + 0.95 * pow(1.0 - max(dot(PN, V), 0.0), 5.0);
            float glint = pow(max(dot(reflect(-L, PN), V), 0.0), 90.0) * shadow;
            vec3 puddleCol = mix(vec3(0.02, 0.04, 0.06), fogColor, fres) + sunColor * glint;
            col = mix(col, puddleCol, puddle * 0.9);
        }
    }

    // ---- snow cover: only in the cold highlands (snowFrac), on up-facing ground.
    float snw = precip * snowFrac;
    if (snw > 0.001) {
        float cover = smoothstep(0.30, 0.80, N.y);              // flatter -> more snow
        float spatch = 0.7 + 0.3 * vn2(fragPos.xz * 0.25);
        float amt = clamp(snw * cover * spatch, 0.0, 0.92);
        vec3 snowCol = vec3(0.90, 0.93, 0.98) * (ambient + diffuse * 0.6 + 0.25);
        col = mix(col, snowCol, amt);
    }

    float d = length(viewPos - fragPos);
    float fog = clamp(1.0 - exp(-fogDensity * d), 0.0, 1.0);
    col = mix(col, fogColor, fog);
    finalColor = vec4(col, fragColor.a);
}
`

Lighting :: struct {
	shader:             rl.Shader,
	material:           rl.Material,
	loc_light_dir:      c.int,
	loc_sky_ambient:    c.int,
	loc_ground_ambient: c.int,
	loc_sun_color:      c.int,
	loc_view:           c.int,
	loc_fog_color:      c.int,
	loc_fog_density:    c.int,
	loc_light_vp:       c.int,
	loc_shadow_map:     c.int,
	loc_num_lights:     c.int,
	loc_light_pos:      c.int,
	loc_light_col:      c.int,
	loc_light_rad:      c.int,
	loc_wetness:        c.int,
	loc_time:           c.int,
}

make_lighting :: proc() -> Lighting {
	l: Lighting
	l.shader = rl.LoadShaderFromMemory(LIGHTING_VS, LIGHTING_FS)
	l.loc_light_dir = rl.GetShaderLocation(l.shader, "lightDir")
	l.loc_sky_ambient = rl.GetShaderLocation(l.shader, "skyAmbient")
	l.loc_ground_ambient = rl.GetShaderLocation(l.shader, "groundAmbient")
	l.loc_sun_color = rl.GetShaderLocation(l.shader, "sunColor")
	l.loc_view = rl.GetShaderLocation(l.shader, "viewPos")
	l.loc_fog_color = rl.GetShaderLocation(l.shader, "fogColor")
	l.loc_fog_density = rl.GetShaderLocation(l.shader, "fogDensity")
	l.loc_light_vp = rl.GetShaderLocation(l.shader, "lightVP")
	l.loc_shadow_map = rl.GetShaderLocation(l.shader, "shadowMap")
	l.loc_num_lights = rl.GetShaderLocation(l.shader, "numLights")
	l.loc_light_pos = rl.GetShaderLocation(l.shader, "lightPos")
	l.loc_light_col = rl.GetShaderLocation(l.shader, "lightCol")
	l.loc_light_rad = rl.GetShaderLocation(l.shader, "lightRad")
	l.loc_wetness = rl.GetShaderLocation(l.shader, "wetness")
	l.loc_time = rl.GetShaderLocation(l.shader, "time")
	l.material = rl.LoadMaterialDefault()
	l.material.shader = l.shader
	return l
}

update_lighting :: proc(
	l: Lighting,
	light_dir, sky_amb, ground_amb, sun_color, view_pos, fog_color: rl.Vector3,
	fog_density: f32,
	light_vp: rl.Matrix,
	shadow_map: rl.Texture2D,
	lights: []Point_Light,
	wetness, time: f32,
) {
	ld := light_dir
	sa := sky_amb
	ga := ground_amb
	sc := sun_color
	vp := view_pos
	fc := fog_color
	fd := fog_density
	wet := wetness
	t := time
	rl.SetShaderValue(l.shader, l.loc_light_dir, &ld, .VEC3)
	rl.SetShaderValue(l.shader, l.loc_sky_ambient, &sa, .VEC3)
	rl.SetShaderValue(l.shader, l.loc_ground_ambient, &ga, .VEC3)
	rl.SetShaderValue(l.shader, l.loc_sun_color, &sc, .VEC3)
	rl.SetShaderValue(l.shader, l.loc_view, &vp, .VEC3)
	rl.SetShaderValue(l.shader, l.loc_fog_color, &fc, .VEC3)
	rl.SetShaderValue(l.shader, l.loc_fog_density, &fd, .FLOAT)
	rl.SetShaderValue(l.shader, l.loc_wetness, &wet, .FLOAT)
	rl.SetShaderValue(l.shader, l.loc_time, &t, .FLOAT)
	rl.SetShaderValueMatrix(l.shader, l.loc_light_vp, light_vp)
	rl.SetShaderValueTexture(l.shader, l.loc_shadow_map, shadow_map)

	poss: [MAX_POINT_LIGHTS]rl.Vector3
	cols: [MAX_POINT_LIGHTS]rl.Vector3
	rads: [MAX_POINT_LIGHTS]f32
	n := min(len(lights), MAX_POINT_LIGHTS)
	for i in 0 ..< n {
		poss[i] = lights[i].pos
		cols[i] = lights[i].color
		rads[i] = lights[i].radius
	}
	nn := c.int(n)
	rl.SetShaderValue(l.shader, l.loc_num_lights, &nn, .INT)
	if n > 0 {
		rl.SetShaderValueV(l.shader, l.loc_light_pos, &poss[0], .VEC3, nn)
		rl.SetShaderValueV(l.shader, l.loc_light_col, &cols[0], .VEC3, nn)
		rl.SetShaderValueV(l.shader, l.loc_light_rad, &rads[0], .FLOAT, nn)
	}
}

destroy_lighting :: proc(l: Lighting) {
	rl.UnloadShader(l.shader)
}
