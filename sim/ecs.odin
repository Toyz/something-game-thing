package sim

// A real, generic Entity-Component-System — part of the simulated world (the
// player, dynamic lights, and later creatures/items are entities).
//
//   * Entities are VERSIONED handles ({id,gen}); a reused id fails `alive()` on
//     stale handles, so dangling references never read the wrong entity.
//   * Components of ANY type live in type-erased SPARSE SETS keyed by typeid.
//     Adding a component type is just `add(w, e, MyComp{...})`.
//   * O(1) add/get/has/remove; packed storage for cache-friendly `view()`.

Entity :: struct {
	id:  u32,
	gen: u32,
}

@(private)
Slot :: struct {
	gen:   u32,
	alive: bool,
}

@(private)
Store :: struct {
	elem_size: int,
	data:      [dynamic]byte,
	ents:      [dynamic]u32,
	sparse:    map[u32]int,
}

ECS :: struct {
	slots:  [dynamic]Slot,
	free:   [dynamic]u32,
	stores: map[typeid]^Store,
}

ecs_init :: proc() -> ECS {
	return ECS{stores = make(map[typeid]^Store)}
}

ecs_destroy :: proc(w: ^ECS) {
	for _, s in w.stores {
		delete(s.data)
		delete(s.ents)
		delete(s.sparse)
		free(s)
	}
	delete(w.stores)
	delete(w.slots)
	delete(w.free)
}

spawn :: proc(w: ^ECS) -> Entity {
	id: u32
	if len(w.free) > 0 {
		id = pop(&w.free)
	} else {
		id = u32(len(w.slots))
		append(&w.slots, Slot{})
	}
	w.slots[id].alive = true
	return {id, w.slots[id].gen}
}

alive :: proc(w: ^ECS, e: Entity) -> bool {
	return int(e.id) < len(w.slots) && w.slots[e.id].alive && w.slots[e.id].gen == e.gen
}

destroy :: proc(w: ^ECS, e: Entity) {
	if !alive(w, e) do return
	for _, s in w.stores do store_remove(s, e.id)
	w.slots[e.id].alive = false
	w.slots[e.id].gen += 1
	append(&w.free, e.id)
}

@(private)
store_of :: proc(w: ^ECS, id: typeid, size: int) -> ^Store {
	if s, ok := w.stores[id]; ok do return s
	s := new(Store)
	s.elem_size = size
	s.sparse = make(map[u32]int)
	w.stores[id] = s
	return s
}

@(private)
at :: proc(s: ^Store, idx: int, $T: typeid) -> ^T {
	return cast(^T)cast(rawptr)&s.data[idx * s.elem_size]
}

@(private)
store_remove :: proc(s: ^Store, id: u32) {
	idx, ok := s.sparse[id]
	if !ok do return
	last := len(s.ents) - 1
	es := s.elem_size
	if idx != last {
		copy(s.data[idx * es:(idx + 1) * es], s.data[last * es:(last + 1) * es])
		moved := s.ents[last]
		s.ents[idx] = moved
		s.sparse[moved] = idx
	}
	resize(&s.data, last * es)
	pop(&s.ents)
	delete_key(&s.sparse, id)
}

add :: proc(w: ^ECS, e: Entity, comp: $T) {
	if !alive(w, e) do return
	s := store_of(w, typeid_of(T), size_of(T))
	if idx, ok := s.sparse[e.id]; ok {
		at(s, idx, T)^ = comp
		return
	}
	idx := len(s.ents)
	resize(&s.data, (idx + 1) * s.elem_size)
	at(s, idx, T)^ = comp
	append(&s.ents, e.id)
	s.sparse[e.id] = idx
}

get :: proc(w: ^ECS, e: Entity, $T: typeid) -> ^T {
	if !alive(w, e) do return nil
	s, ok := w.stores[typeid_of(T)]
	if !ok do return nil
	idx, ok2 := s.sparse[e.id]
	if !ok2 do return nil
	return at(s, idx, T)
}

has :: proc(w: ^ECS, e: Entity, $T: typeid) -> bool {
	if !alive(w, e) do return false
	s, ok := w.stores[typeid_of(T)]
	if !ok do return false
	_, ok2 := s.sparse[e.id]
	return ok2
}

// Packed view of all components of type T with parallel entity ids. Don't
// add/remove T while iterating (may reallocate).
view :: proc(w: ^ECS, $T: typeid) -> (comps: []T, ents: []u32) {
	s, ok := w.stores[typeid_of(T)]
	if !ok do return nil, nil
	n := len(s.ents)
	comps = (cast([^]T)cast(rawptr)raw_data(s.data))[:n]
	ents = s.ents[:]
	return
}

// ---- built-in components -------------------------------------------------
Transform :: struct {
	pos:   [3]f32,
	yaw:   f32,
	pitch: f32,
}

Light :: struct {
	color:  [3]f32,
	radius: f32,
	on:     bool,
}
