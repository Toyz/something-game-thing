package engine

// Tiny deterministic xorshift RNG — used for reproducible procedural placement.
Rng :: struct {
	state: u64,
}

rng_next :: proc(r: ^Rng) -> u32 {
	x := r.state
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	r.state = x
	return u32(x >> 32)
}

rng_f32 :: proc(r: ^Rng) -> f32 {
	return f32(rng_next(r)) / f32(max(u32))
}
