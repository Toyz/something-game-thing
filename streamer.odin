package main

// Asynchronous chunk streaming.
//
// Chunk generation (surface-nets meshing, the sky-light bake, worm-cave carving,
// prop + grass scatter) is by far the heaviest CPU work in the game, and doing
// it inline on the main thread stalls rendering every time terrain streams in —
// the "loading lag". So a dedicated worker thread builds chunks in the
// background and the main thread only does the one step that MUST be on it: the
// GPU upload (rl.UploadMesh).
//
// Handoff:
//   main  -> worker : `pending`  (coords to build, rebuilt nearest-first each frame)
//   worker -> main  : `done`     (finished, un-uploaded chunks awaiting upload)
// Both are guarded by `mu`; the worker sleeps on `cv` when there is nothing to
// build. The heavy build runs OUTSIDE the lock, so the main thread never waits
// on it.

import "core:sync"
import "core:thread"
import rl "vendor:raylib"

MAX_UPLOADS_PER_FRAME :: 3 // bound the per-frame GPU upload cost

Streamer :: struct {
	seed:         i64,
	worker:       ^thread.Thread,
	mu:           sync.Mutex,
	cv:           sync.Cond,
	run:          bool,
	pending:      [dynamic][2]int, // build queue, nearest-first (main writes, worker pops)
	done:         [dynamic]Chunk,  // built + un-uploaded, awaiting the main thread
	building:     [2]int,          // what the worker is on right now
	has_building: bool,
}

streamer_start :: proc(s: ^Streamer, seed: i64) {
	s.seed = seed
	s.run = true
	s.worker = thread.create(streamer_worker)
	s.worker.data = s
	thread.start(s.worker)
}

streamer_stop :: proc(s: ^Streamer) {
	sync.mutex_lock(&s.mu)
	s.run = false
	sync.mutex_unlock(&s.mu)
	sync.cond_signal(&s.cv)
	if s.worker != nil {
		thread.join(s.worker)
		thread.destroy(s.worker)
		s.worker = nil
	}
	for ch in s.done do chunk_free(ch) // discard builds that never got uploaded
	delete(s.done)
	delete(s.pending)
}

// The worker loop: wait for work, build one chunk (no lock held), publish it.
streamer_worker :: proc(t: ^thread.Thread) {
	s := cast(^Streamer)t.data
	for {
		sync.mutex_lock(&s.mu)
		for s.run && len(s.pending) == 0 {
			sync.cond_wait(&s.cv, &s.mu)
		}
		if !s.run {
			sync.mutex_unlock(&s.mu)
			return
		}
		coord := s.pending[0]
		ordered_remove(&s.pending, 0)
		s.building = coord
		s.has_building = true
		sync.mutex_unlock(&s.mu)

		ch := build_chunk_cpu(coord, s.seed) // the expensive part, off the main thread

		sync.mutex_lock(&s.mu)
		append(&s.done, ch)
		s.has_building = false
		sync.mutex_unlock(&s.mu)
	}
}

// Build all of a chunk's CPU-side data. NO GL calls — the meshes are left
// un-uploaded for the main thread. Safe to run on the worker: every input is
// deterministic (seed + coord) and worm_carve is internally locked.
build_chunk_cpu :: proc(coord: [2]int, seed: i64) -> Chunk {
	ch: Chunk
	ch.coord = coord
	ch.mesh = build_chunk_mesh(coord.x, coord.y, seed)
	ch.water, ch.has_water = build_chunk_water(coord.x, coord.y, seed)
	cxw := f32(coord.x * CHUNK_SIZE) + f32(CHUNK_SIZE) * 0.5
	czw := f32(coord.y * CHUNK_SIZE) + f32(CHUNK_SIZE) * 0.5
	ch.center = {cxw, height_at(cxw, czw, seed) - 18, czw}
	ch.radius = 44
	scatter_props(&ch, seed)
	scatter_grass(&ch, seed)
	return ch
}
