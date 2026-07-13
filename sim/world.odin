package sim

// The World is the single source of truth: a simulation advanced by a
// fixed-timestep tick. Rendering (in the root package) only ever READS this
// state — it never authors terrain, water, or weather.
//
//   world_tick(dt): advance climate + fluid one step.
//
// Stage 1 has the terrain field + climate live and the fluid as a stub; later
// stages fill in the fluid simulation (rain -> pools -> rivers -> sea), erosion,
// and a voxel terrain layer for caves.

WORLD_SEA_LEVEL :: f32(0.0)

World :: struct {
	seed:    i64,
	time:    f64, // simulation time in seconds
	tick:    u64,
	climate: Climate,
	river:   River, // drainage network — carves real river valleys into the terrain
	fluid:   Fluid,
	ecs:     ECS,
	player:  Entity, // the player is an entity with a Transform
}

world_create :: proc(seed: i64) -> ^World {
	w := new(World)
	w.seed = seed
	climate_init(&w.climate)
	fluid_init(&w.fluid)
	climate_update(&w.climate, 0) // prime derived state for frame 0
	river_build(w) // carve the drainage network first — terrain_height reads it

	w.ecs = ecs_init()
	w.player = spawn(&w.ecs)
	sh := terrain_height(w, 0, 0)
	add(&w.ecs, w.player, Transform{pos = {0, sh + 2, 0}, pitch = -0.1})
	return w
}

world_destroy :: proc(w: ^World) {
	ecs_destroy(&w.ecs)
	fluid_destroy(&w.fluid)
	river_destroy(&w.river)
	free(w)
}

// Advance the simulation by dt (the loop drives this at a fixed timestep).
world_tick :: proc(w: ^World, dt: f32) {
	w.time += f64(dt)
	w.tick += 1
	climate_update(&w.climate, w.time)
	fluid_step(w, dt)
}
