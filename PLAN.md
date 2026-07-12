# Roadmap

A milestone-by-milestone path from "static terrain viewer" to an actual
small explorable low-poly world — ordered so each step teaches one new
Odin/raylib/gamedev concept before moving on.

## Milestone 1 — Walk on the terrain
**Concept: sampling your own generated data at runtime**

Right now the camera just floats. Replace the free-fly camera with a
simple controller:
- Keep XZ movement from WASD, but each frame call `height_at(x, z, seed)`
  under the player's position and set `camera.position.y = height + eye_height`.
- Add basic gravity/jump later once this works — for now, "always snapped
  to ground" is enough to feel like walking.

This is the natural next step because it forces you to reuse the exact
same height function that built the mesh, which is the core trick behind
procedural worlds: the *shape* and the *simulation* share one source of
truth.

## Milestone 2 — Bigger worlds via chunking
**Concept: spatial partitioning / streaming**

`GRID_SIZE` = 64 is fine, but a real explorable world needs to be much
bigger than what you'd want to build as one mesh. Split the terrain into
fixed-size chunks (e.g. 32x32 cells each):
- Each chunk is its own `rl.Mesh` positioned by an offset.
- Generate/upload a chunk lazily the first time the player gets near it,
  keep a simple map (chunk coord -> Model) of what's loaded.
- Unload chunks that are far from the player.

This is where Odin's manual memory model actually pays off — you're in
full control of exactly when GPU buffers get created and freed.

## Milestone 3 — Procedural props
**Concept: instancing + using terrain data to drive placement**

Scatter code-generated trees/rocks on the terrain instead of leaving it
bare:
- A "tree" can just be a cone + cylinder built the same way the terrain
  triangles are (no imported models).
- Use `height_at` and the surface normal (slope) to decide where props are
  allowed — e.g. no trees on steep cliffs or above the snow line, matching
  the same thresholds already used in `terrain_color`.
- Look at `rl.DrawMeshInstanced` once you have more than a few hundred
  props — drawing each one as a separate `DrawModel` call will get slow.

## Milestone 4 — Water
**Concept: transparency + a second shader**

Add a flat, semi-transparent plane at a fixed height as "sea level":
- Anywhere terrain height is below that plane will look like it's
  underwater, which also gives you a free reason to add a sand/shore
  color band in `terrain_color`.
- Write a second tiny shader for the water surface — even just animating
  a sine-wave vertex offset over time is a good first taste of
  time-based (not just lighting-based) shaders.

## Milestone 5 — Day/night or weather (optional, for fun)
**Concept: driving a shader uniform from game time**

You already pass `lightDir` and `ambient` into the shader as uniforms.
Instead of setting them once at startup, update them every frame based on
elapsed time — rotate `lightDir` slowly to simulate a sun moving across
the sky, and shift `ambient` toward blue/dark as it gets low. Small change,
but it's a good demonstration of the fact that "shader uniforms" are just
a live communication channel between your Odin code and the GPU each frame.

---

Suggested order to actually do this in: **1 → 2 → 3**, then 4 and 5 in
whichever order sounds more fun — they're independent of each other.
