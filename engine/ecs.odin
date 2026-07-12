package engine

// A real, generic Entity-Component-System.
//
//   * Entities are VERSIONED handles ({id, gen}) — after an entity is destroyed
//     and its id reused, old handles fail `alive()`, so stale references never
//     silently read the wrong entity.
//   * Components of ANY type live in type-erased SPARSE SETS keyed by typeid.
//     Adding a new component type is `add(w, e, MyComponent{...})` — nothing in
//     the ECS itself changes.
//   * O(1) add / remove / has / get; components are stored densely (packed) for
//     cache-friendly iteration via view().
//   * Systems are just procs that call view()/get() — see gather_point_lights.

import rl "vendor:raylib"

Entity :: struct {
	id:  u32,
	gen: u32,
}

@(private)
Slot :: struct {
	gen:   u32,
	alive: bool,
}

// A type-erased sparse set: `data` is a packed byte array of `elem_size`-sized
// components; `ents[i]` is the entity owning dense slot i; `sparse` maps an
// entity id to its dense index.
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
	return Entity{id = id, gen = w.slots[id].gen}
}

alive :: proc(w: ^ECS, e: Entity) -> bool {
	return int(e.id) < len(w.slots) && w.slots[e.id].alive && w.slots[e.id].gen == e.gen
}

destroy :: proc(w: ^ECS, e: Entity) {
	if !alive(w, e) do return
	for _, s in w.stores do store_remove(s, e.id)
	w.slots[e.id].alive = false
	w.slots[e.id].gen += 1 // invalidate every outstanding handle to this id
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
		// swap-remove: move the last dense component into the hole
		copy(s.data[idx * es:(idx + 1) * es], s.data[last * es:(last + 1) * es])
		moved := s.ents[last]
		s.ents[idx] = moved
		s.sparse[moved] = idx
	}
	resize(&s.data, last * es)
	pop(&s.ents)
	delete_key(&s.sparse, id)
}

// Add (or overwrite) a component of any type on an entity.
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
	return get_by_id(w, e.id, T)
}

get_by_id :: proc(w: ^ECS, id: u32, $T: typeid) -> ^T {
	s, ok := w.stores[typeid_of(T)]
	if !ok do return nil
	idx, ok2 := s.sparse[id]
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

remove :: proc(w: ^ECS, e: Entity, $T: typeid) {
	if s, ok := w.stores[typeid_of(T)]; ok do store_remove(s, e.id)
}

// Packed view of all components of type T, with the parallel entity ids. Don't
// add/remove components of type T while iterating (it may reallocate).
view :: proc(w: ^ECS, $T: typeid) -> (comps: []T, ents: []u32) {
	s, ok := w.stores[typeid_of(T)]
	if !ok do return nil, nil
	n := len(s.ents)
	comps = (cast([^]T)cast(rawptr)raw_data(s.data))[:n]
	ents = s.ents[:]
	return
}

// ---- built-in components + a system ---------------------------------------

Transform :: struct {
	pos:   rl.Vector3,
	yaw:   f32,
	scale: f32,
}

Light :: struct {
	color:  rl.Vector3,
	radius: f32,
	on:     bool,
}

// System: gather every enabled Light entity (that also has a Transform) into a
// Point_Light buffer for the lighting shader. Returns the count written.
gather_point_lights :: proc(w: ^ECS, out: []Point_Light) -> int {
	lights, ents := view(w, Light)
	n := 0
	for i in 0 ..< len(lights) {
		if !lights[i].on do continue
		if n >= len(out) do break
		pos: rl.Vector3
		if tf := get_by_id(w, ents[i], Transform); tf != nil do pos = tf.pos
		out[n] = Point_Light{pos, lights[i].color, lights[i].radius}
		n += 1
	}
	return n
}
