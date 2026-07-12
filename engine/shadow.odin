package engine

// Sun shadow mapping. The engine owns the depth framebuffer, the orthographic
// sun camera and the light view-projection matrix. The game supplies the shadow
// casters: call shadow_begin, draw geometry with `shadow.depth_mat`, then
// shadow_end. The lighting shader consumes shadow.light_vp + shadow.rt.depth.
//
// Follows raylib's shaders_shadowmap example, adapted to Odin.

import "core:c"
import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

SHADOW_RES    :: 2048  // shadow map resolution
SHADOW_EXTENT :: 90.0  // half-size of the ortho area covered (world units)
SHADOW_DIST   :: 220.0 // how far back the sun camera sits

DEPTH_VS: cstring : `#version 330
in vec3 vertexPosition;
uniform mat4 mvp;
void main() { gl_Position = mvp * vec4(vertexPosition, 1.0); }
`
DEPTH_FS: cstring : `#version 330
void main() {}   // depth is written automatically
`

Shadow :: struct {
	rt:           rl.RenderTexture2D,
	depth_shader: rl.Shader,
	depth_mat:    rl.Material,
	light_cam:    rl.Camera3D,
	light_vp:     rl.Matrix,
}

init_shadow :: proc() -> Shadow {
	s: Shadow
	s.rt.id = rlgl.LoadFramebuffer()
	s.rt.texture.width = SHADOW_RES
	s.rt.texture.height = SHADOW_RES
	rlgl.EnableFramebuffer(s.rt.id)
	s.rt.depth.id = rlgl.LoadTextureDepth(SHADOW_RES, SHADOW_RES, false) // sampleable depth texture
	s.rt.depth.width = SHADOW_RES
	s.rt.depth.height = SHADOW_RES
	s.rt.depth.mipmaps = 1
	s.rt.depth.format = rl.PixelFormat(19) // DEPTH_COMPONENT_24
	rlgl.FramebufferAttach(
		s.rt.id,
		s.rt.depth.id,
		c.int(rlgl.FramebufferAttachType.DEPTH),
		c.int(rlgl.FramebufferAttachTextureType.TEXTURE2D),
		0,
	)
	rlgl.DisableFramebuffer()

	s.depth_shader = rl.LoadShaderFromMemory(DEPTH_VS, DEPTH_FS)
	s.depth_mat = rl.LoadMaterialDefault()
	s.depth_mat.shader = s.depth_shader
	return s
}

// Aim the sun camera at `center`, bind the depth framebuffer and capture the
// light view-projection matrix. The caller draws casters with s.depth_mat, then
// calls shadow_end.
shadow_begin :: proc(s: ^Shadow, light_dir, center: rl.Vector3) {
	ld := rl.Vector3Normalize(light_dir)
	s.light_cam.position = center - ld * SHADOW_DIST
	s.light_cam.target = center
	s.light_cam.up = {0, 1, 0}
	if abs(ld.y) > 0.98 do s.light_cam.up = {0, 0, 1} // avoid degenerate look-at near vertical sun
	s.light_cam.fovy = SHADOW_EXTENT * 2 // ortho: fovy = world-height covered
	s.light_cam.projection = .ORTHOGRAPHIC

	rl.BeginTextureMode(s.rt)
	rl.ClearBackground(rl.WHITE)
	rl.BeginMode3D(s.light_cam)
	s.light_vp = rlgl.GetMatrixModelview() * rlgl.GetMatrixProjection()
}

shadow_end :: proc(s: ^Shadow) {
	rl.EndMode3D()
	rl.EndTextureMode()
}

destroy_shadow :: proc(s: Shadow) {
	rl.UnloadShader(s.depth_shader)
	rlgl.UnloadFramebuffer(s.rt.id)
	rl.UnloadTexture(s.rt.depth)
}
