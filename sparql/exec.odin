// Execution: turning a plan into a stream of solutions (SPARQL-T-0011).
//
// The shape is pull-based. A consumer asks the root operator for the
// next solution; the root asks its input; a basic graph pattern at the
// bottom asks the store. Nothing materializes a result set, and the
// streaming operators allocate nothing per solution — the row buffer,
// the per-pattern iterators, and their bookkeeping are all allocated
// once when execution is set up.
//
// **How a basic graph pattern runs.** Its patterns are visited in join
// order as a chain of index probes. At each depth, whatever the row
// already binds is substituted into the pattern and the store is asked
// to match it; a variable still unbound becomes a wildcard. So
// `?x :p ?y . ?y :q ?z` does not scan `?y :q ?z` and filter — it asks
// the store for exactly the quads whose subject is the `?y` the previous
// depth produced. Backtracking undoes the bindings a depth made and asks
// its iterator for the next quad; when a depth runs out, its iterator is
// closed and the search moves back up.
//
// **How the store is bound (SPARQL-T-0031).** Directly. The executor
// holds one `record.Snapshot` and asks it; `match_open` and `match_next`
// below are the whole read seam, and they are ordinary procedures.
//
// Until the port this file was generic over a backend — `Exec($D, $It)`,
// with match, match_next and match_destroy threaded through every
// operator as compile-time procedure constants so that the engine core
// could name no backend and the instantiation packages could supply the
// adapters. odin-rdf-record is the one and only store (owner,
// 2026-08-24), which retires the reason rather than re-points it: the
// type parameters, the three constants and the six procedure types that
// carried calls back across the seam are gone, not renamed. What that
// bought is visible at every call site — an EXISTS or a path step is now
// a call to `exec_exists` or `exec_path_expand` where it used to be a
// procedure value routed through a concrete adapter in another package,
// because the compiler could not close a cycle of generic
// instantiations.
//
// **Why the tree walk is still a loop and not recursion.** It was
// written that way because a generic procedure taking compile-time
// procedure constants and calling itself sends the Odin compiler
// (dev-2026-07) into unbounded instantiation. That constraint is gone
// with the generics, and the shape is kept anyway: an operator here is
// already a resumable state machine, the driver hands a child's solution
// to its parent without a stack frame per level, and a plan's depth is
// the query's rather than the machine's. Rewriting it as recursion would
// be a large change that buys nothing.
package sparql

import "base:runtime"
import "core:strings"

import rdf "rdf:rdf"
import record "record:record"

// Exec_Kind tags an operator node. The nodes are one struct rather than
// a union of per-operator types because the executor is generic over the
// backend's iterator type: a union of parametric nodes buys nothing over
// a tag when every node already carries the same type parameter.
//
// The tree is held as a flat array with children named by index, not by
// pointer. That is not a micro-optimization — a parametric struct that
// points at itself sends the Odin compiler into unbounded instantiation,
// so an index is the representation that compiles at all.
Exec_Kind :: enum {
	Nothing,
	Unit,
	BGP,
	NPS,
	Path,
	Project,
	Distinct,
	Slice,
	Filter,
	Union,
	Left_Join,
	Minus,
	Join,
	Extend,
	Table,
	Materialized,
	Graph_Scan,
	Graph_Bind,
	Group,
	Order,
}

// Exec_Node is one operator, instantiated for a backend's iterator type.
// Op_Phase is where a two-input operator is in its own little state
// machine. The driver rebuilds its walk on every call, so an operator
// that is halfway through its right side has to remember that itself.
Op_Phase :: enum {
	Need_Left,
	Pull_Right,
}

// Merge_Cursor is a scan with its current fact read out — the one
// lookahead a merge join needs, since deciding whether a cursor has
// reached a join value means having already looked at the fact.
//
// It is a value, and that is the point: `record.Scan` is a slice over a
// permutation plus its residual checks, so copying a Merge_Cursor
// snapshots a position exactly, lookahead included. That is what lets
// the merge replay a run of equal join values for a repeated left row
// without buffering it or opening a second scan.
Merge_Cursor :: struct {
	scan:  record.Scan,
	quad:  Encoded_Quad,
	valid: bool, // false once the scan is spent; quad is then meaningless
}

// Exec_Node is one operator's state, instantiated for a backend's
// iterator type. Every operator shares the struct — see Exec_Kind for
// why — so most of its fields belong to one kind and are zero in the
// rest; the comments below say which.
Exec_Node :: struct {
	kind:  Exec_Kind,
	input: int, // the (left) input: an index into Exec.nodes; -1 for a leaf
	right: int, // the second input, for the binary operators; -1 otherwise

	// The lowest node index belonging to this node's subtree. Children
	// are built before their parent, so a subtree is a contiguous range
	// — which is how it is reset without recursing (see node_reset).
	subtree_start: int,

	// Nothing / Unit
	produced_unit: bool,

	// BGP
	bgp:         ^Plan_BGP,
	iters:       []record.Scan,
	iter_open:   []bool,
	// What each depth bound, so backtracking can release exactly that.
	// A depth binds at most the four quad positions — plus, when the
	// pattern has triple terms in it, the three components of each of
	// its shapes.
	bound_slots: [][]int,
	// The one array every row above is a slice of.
	bound_backing: []int,
	bound_count: []int,
	depth:       int,
	started:     bool,

	// **Every kind, not just a basic graph pattern**, and the one field
	// here that says a run is over rather than what it is doing: this
	// node has produced its last solution and must not be entered again
	// (SPARQL-T-0055). `started` alone gives a source two states where
	// the walk needs three -- fresh, running, finished -- and without the
	// third a BGP that has backtracked to depth -1 reads as "running" on
	// the next call and re-opens its deepest iterator against whatever
	// the working row still holds, answering a solution it has already
	// given.
	//
	// It is set by `run` where a walk genuinely ends and cleared by
	// `node_reset`, which is the whole distinction between the two
	// re-entries: a correlated re-run resets its right side before it
	// re-runs it, and a caller pulling an exhausted query cannot. So the
	// driver goes on restarting a finished sub-plan and the caller no
	// longer can, without either being spelled out a second time.
	exhausted:   bool,

	// BGP merge join (Plan_Merge, SPARQL-T-0029). Three cursors over one
	// scan of depth 1's window: `merge_main` is the monotone one and
	// never goes backwards, `merge_group` remembers where the current
	// join value's run of facts began, and `merge_cur` walks that run
	// once per row depth 0 produces. Copying a cursor is how a run is
	// replayed -- a record.Scan is a slice and some registers, so a
	// duplicate left row costs a struct copy rather than a re-open.
	merge_main:  Merge_Cursor,
	merge_group: Merge_Cursor,
	merge_cur:   Merge_Cursor,
	// The join value merge_group is positioned on, and whether it is.
	// Cleared by merge_begin rather than by node_reset, because a run
	// always starts there -- see its comment.
	merge_value: record.Term_ID,
	merge_have:  bool,

	// Project: the slots kept. What it hands out depends on who reads it.
	//
	// Operators above a subquery go on from the working row — a join runs
	// its right side on it, an EXISTS is asked in it — so what the subquery
	// does not project has to be gone from there and not only from the row
	// handed up. It cannot simply be erased, because a basic graph pattern
	// below reads its bindings back when it backtracks. So the subquery's
	// own bindings are put away in `saved` while a solution of it is out
	// (`out`), and put back when it is asked for the next.
	//
	// `detached` is the projection nothing goes on from: the query's own,
	// and one that is read straight into a Materialized node's rows. It
	// hands out a masked copy and leaves the working row alone.
	//
	// masked is that copy, or, for one that is not detached, the bindings
	// the subquery was entered with, which are what its hidden slots show.
	keep:     []bool,
	masked:   []record.Term_ID,
	detached: bool,
	out:      bool,

	// Distinct
	seen: map[string]bool,
	// The slots a solution is compared by, and a row of just those to
	// compare. A Group has them too, for COUNT(DISTINCT *).
	compared:     []int,
	compared_row: []record.Term_ID,

	// Slice
	start:   int,
	length:  int,
	skipped: int,
	emitted: int,

	// Filter, and the LeftJoin conditions
	conditions: []Expr,

	// Two-input operators
	phase:   Op_Phase,
	matched: bool,
	saved:   []record.Term_ID,

	// Table and Materialized: a stored solution sequence, merged into
	// the current bindings one row at a time. set_slots records what the
	// current row bound so the next one can release it.
	table:      ^Plan_Table,
	rows:       [dynamic][]record.Term_ID,
	row_at:     int,
	set_slots:  [dynamic]int,
	collected:  bool,
	// A Materialized node that collects per enclosing solution rather
	// than once, for what GRAPH ?g has to answer graph by graph. See
	// Plan_Materialized.correlated.
	recollect:  bool,

	// Extend (BIND)
	bind_slots: []int,
	bind_exprs: []Expr,

	// Graph_Scan, and Graph_Bind's internal graph slot
	graph_slot: int,
	graph_seen: map[record.Term_ID]bool,
	graph_list: [dynamic]record.Term_ID, // graph_seen, in the order met

	// Graph_Bind: the query's ?g, and whatever it was bound to when the
	// operator was entered. The second is not the same as reading the slot
	// per solution — this operator writes that slot, so by the second
	// solution the row would be reporting the operator's own last answer.
	graph_var:  int,
	graph_outer: record.Term_ID,

	// Group and Order, the blocking operators. Both fill `rows` with the
	// answers they will hand out and then replay them, so they share the
	// stored-sequence machinery with Materialized — but they *replace*
	// the working row rather than merging into it, because their output
	// is a solution in its own right and not a row to be joined.
	group:       ^Plan_Group,
	groups:      [dynamic]Group_State,
	group_index: map[string]int,
	// Scratch reused per solution: the group key being built, and the
	// key expressions' values, which are needed twice — once to identify
	// the group and once, for a new group, to bind it.
	key_builder: strings.Builder,
	key_values:  []Value,
	key_direct:  []record.Term_ID,

	order:     ^Plan_Order,
	sort_keys: [dynamic][]Sort_Key,

	// NPS: a negated property set in one direction. It shares the basic
	// graph pattern's single-depth iterator machinery, so node_reset closes
	// its cursor and releases its bindings without a case of its own.
	nps:           ^Plan_NPS,

	// Path: §18.4's repeat forms, evaluated as a breadth-first traversal.
	//
	// starts is what the traversal begins from — one endpoint, or every
	// node of the active graph when neither end is fixed. result is the set
	// of nodes reached from the current start, in the order they were
	// found, and it is a list as well as a set because solutions are handed
	// out one at a time across calls. queue is the frontier; expanded keeps
	// a cycle from queueing a node twice, which is the whole of the
	// termination argument.
	path:          ^Plan_Path,
	path_starts:   [dynamic]record.Term_ID,
	path_result:   [dynamic]record.Term_ID,
	path_queue:    [dynamic]record.Term_ID,
	path_step_out: [dynamic]record.Term_ID,
	path_seen:     map[record.Term_ID]bool,
	path_expanded: map[record.Term_ID]bool,
	path_nodes:    map[record.Term_ID]bool,
	path_start:    record.Term_ID,
	path_at:       int,
	start_at:      int,
	queue_at:      int,
	// backward traverses the step from its object end, which is how a
	// pattern with a fixed object is answered without enumerating a graph.
	backward:      bool,
	// check_nodes is §18.4's nodes(G) restriction on the zero-length path,
	// which applies exactly when both endpoints are variables in the
	// pattern. Decided once per run, from the plan and not from the row.
	check_nodes:   bool,
}

// **Path_Expander, Triple_Reader and the rest of the backend-spanning
// procedure types are gone (SPARQL-T-0031).** Six of them existed so
// that this package could name no backend: three hot-path procedure
// constants threaded through every operator, and three procedure values
// for the calls that had to cross back into generic code. The owner's
// decision that odin-rdf-record is the one and only store retires the
// reason, so the executor is concrete and every one of them is an
// ordinary call — `record.snapshot_triple_parts` in place of
// Triple_Reader, `exec_path_expand` called directly in place of
// Path_Expander, `exec_exists` in place of Exists_Runner.
//
// The compiler hang that shaped the old design (dev-2026-07: a generic
// procedure taking compile-time procedure constants cannot be part of a
// call cycle) was a property of the *generic* procedures. Nothing here
// is generic now, so the cycles close: a path's step runs an operator
// tree by calling into the executor, and the executor calls back.

// match_open asks the snapshot for a pattern and returns the scan.
//
// This is the whole of the read seam that survives — record's
// `snapshot_match` narrows to a window over one permutation and
// `range_iter` binds the filters. Origin has no default in record
// (api.md par. 12.5): a query answers about what the dataset says,
// asserted and entailed alike, so `.Any` is stated here once.
//
// The `Range` is named rather than passed straight through so that the
// instrumented build can price it: `range_len` is the window the
// pattern's prefix could narrow to, and what the scan then filters
// residually is invisible from this side of the seam. The plain build
// compiles the two forms identically — see `counting.odin`.
@(private = "file")
match_open :: proc(e: ^Exec, pattern: Match_Pattern) -> record.Scan {
	p := record.Pattern {
		s = pattern[QUAD_S],
		p = pattern[QUAD_P],
		o = pattern[QUAD_O],
		g = pattern[QUAD_G],
	}
	r := record.snapshot_match(e.snapshot, p)
	when SPARQL_COUNT_READS {
		read_counts.match += 1
		read_counts.store_ops += 1
		read_counts.candidates += record.range_len(r)
	}
	return record.range_iter(r, e.filter)
}

// match_open_as is match_open with the permutation named rather than
// chosen -- `snapshot_match_as` in place of `snapshot_match`, and
// nothing else different, counters included.
//
// Only the merge join calls it (SPARQL-T-0029), and only to get a window
// that ascends in the join variable. It is not a wider read: the order
// it is given prefixes on the pattern's ground components, which is what
// `choose_order` prefixes on too, so the window holds the same facts.
@(private = "file")
match_open_as :: proc(e: ^Exec, pattern: Match_Pattern, order: record.Order) -> record.Scan {
	p := record.Pattern {
		s = pattern[QUAD_S],
		p = pattern[QUAD_P],
		o = pattern[QUAD_O],
		g = pattern[QUAD_G],
	}
	r := record.snapshot_match_as(e.snapshot, p, order)
	when SPARQL_COUNT_READS {
		read_counts.match += 1
		read_counts.store_ops += 1
		read_counts.candidates += record.range_len(r)
	}
	return record.range_iter(r, e.filter)
}

// match_next yields the next matching fact as the engine's own quad.
//
// **The copy is the decided trade** (SPARQL-T-0031, owner 2026-08-24).
// record hands back a `^Fact` with named components; the executor
// indexes a quad by position, four of those sites dynamically. Copying
// the four ids here costs 16 bytes per matched fact and leaves the
// hottest loop in the package untouched. Reinterpreting record's layout
// would be free and is refused: a field reorder there would compile
// cleanly here and corrupt every result.
//
// A scan borrows its snapshot and carries it, so there is nothing to
// close and no error to report — a read on a resident projection cannot
// fail.
@(private = "file")
match_next :: proc(e: ^Exec, it: ^record.Scan) -> (quad: Encoded_Quad, ok: bool) {
	// **The budget's hot tick** (SPARQL-T-0053). A scan step is where the
	// join spends its time, and an operator that steps one does not
	// return to the driver between facts — so a query that answers
	// nothing for a long time is counted here or nowhere. A stopped
	// budget reports the scan exhausted, which is a shape every operator
	// above already handles: a nested loop backtracks a depth per call
	// and unwinds in as many steps as the pattern has depths.
	if !budget_tick(&e.budget) {
		return {}, false
	}
	when SPARQL_COUNT_READS {
		read_counts.next += 1
		read_counts.store_ops += 1
	}
	id, more := record.scan_next(it)
	if !more {
		return {}, false
	}
	f := record.snapshot_fact(it.snap, id)
	return Encoded_Quad{f.s, f.p, f.o, f.g}, true
}

// exec_resolve is the term-binding bridge: the id a ground term has in
// this snapshot, without interning it. A query must never be a write,
// and record's read side has no way to be one.
@(private)
exec_resolve :: proc(snapshot: record.Snapshot, term: rdf.Term) -> (id: record.Term_ID, found: bool) {
	when SPARQL_COUNT_READS {
		read_counts.find += 1
		read_counts.store_ops += 1
	}
	return record.snapshot_resolve(snapshot, term)
}

// exec_triple_parts takes a stored triple term apart into its three
// component ids, for a triple-term pattern that is not ground.
//
// **This is what SPARQL-T-0019 asked the store for and got.** Against
// odin-rdf-store the engine had to materialize the whole term and look
// each component up again — two round trips through the database for
// something the dictionary already knew. record publishes
// `snapshot_triple_parts`, which reads the components straight out of
// the encoding: no allocation, no decode, no recursion, and one
// question rather than four.
@(private)
exec_triple_parts :: proc(
	snapshot: record.Snapshot,
	id: record.Term_ID,
) -> (
	parts: [3]record.Term_ID,
	ok: bool,
) {
	when SPARQL_COUNT_READS {
		read_counts.triple += 1
		read_counts.store_ops += 1
	}
	return record.snapshot_triple_parts(snapshot, id)
}

// Exec is a plan ready to run against one dataset. work is the solution
// row every operator reads and the basic graph patterns write; a row
// handed to a consumer is valid until the next call.
Exec :: struct {
	// The one snapshot every read goes through. A query is defined
	// against one dataset (SPARQL-T-0024), and on record a snapshot is
	// what a dataset *is* — epoch-pinned, refcounted, and unaffected by
	// whatever the writer does next.
	snapshot:  record.Snapshot,
	// The one filter every read goes through (SPARQL-T-0044): origin
	// .Any always, and the application's graph scope — record's own
	// Graph_Scope and, under .Set, the ids the Query owns. It is what
	// makes the set a ceiling: record applies it per fact inside
	// scan_next, below every operator here.
	filter:    record.Filter,
	nodes:     [dynamic]Exec_Node,
	root:      int,
	// The path from the root to the node currently producing, as
	// (node, child) pairs — the child is what makes resuming a two-input
	// operator possible. Sized once at setup: the walk never grows it,
	// so no solution allocates.
	stack:     [dynamic][2]int,
	work:      []record.Term_ID,
	width:     int,
	// One expression context for the whole plan: only one operator
	// evaluates an expression at a time, because a node finishes with a
	// solution before the driver moves on.
	expr:      Expr_Context,
	// Terms the query computed, named by synthetic IDs. Owned here and
	// freed with the execution.
	//
	// computed_index is what keeps a synthetic ID a *name* rather than a
	// serial number: two solutions that compute the same term get the
	// same ID. Without it, `SELECT DISTINCT ?x { VALUES ?x { 1 1 } }`
	// over a store that has never seen 1 would answer twice, because
	// deduplication compares the row's IDs and the two 1s would not be
	// the same one.
	computed:       [dynamic]rdf.Term,
	computed_index: map[string]int,
	computed_key:   strings.Builder,
	// The root node of each EXISTS sub-plan, in the order plan building
	// registered them. They live in the same node array as the main plan
	// — a sub-plan is an ordinary operator tree, just one nothing pulls
	// from until an expression asks.
	exists_roots: [dynamic]int,
	// The named graphs this query ranges over, once some graph scan has run
	// to its end and found them all. Every graph scan in a query asks the
	// same snapshot the same question, and answering it reads the store, so
	// it is answered once: a scan that runs per solution, or one of several
	// in a body, reads this instead.
	graphs:       [dynamic]record.Term_ID,
	graphs_known: bool,
	// The ceiling on what running this query may cost (SPARQL-T-0053).
	// Armed by query_init and ticked at the four places the engine can
	// spin: `match_next` above, and `table_next`, `stored_next` and
	// `replay_next` below — every source either reads the store or
	// answers from memory, and each is counted where it does. Unbudgeted
	// it is one decrement against `max(int)`; see budget.odin.
	budget:    Budget_Run,
	allocator: runtime.Allocator,
}

// exec_init builds the operator tree for a plan. width is the number of
// variable slots the plan was built with (var_slots_count).
exec_init :: proc(
	e: ^Exec,
	plan: Plan,
	slots: ^Var_Slots,
	snapshot: record.Snapshot,
	exists_plans: []Plan,
	exists_nodes: []^Exists_Expr,
	filter: record.Filter,
	allocator := context.allocator,
) {
	e.allocator = allocator
	e.snapshot = snapshot
	e.filter = filter
	width := var_slots_count(slots)
	e.width = width
	e.computed = make([dynamic]rdf.Term, allocator)
	e.computed_index = make(map[string]int, allocator)
	e.computed_key = strings.builder_make(allocator)
	expr_context_init(&e.expr, slots, snapshot, &e.computed, allocator)
	e.work = make([]record.Term_ID, width, allocator)
	for &slot in e.work {
		slot = UNBOUND
	}
	e.nodes = make([dynamic]Exec_Node, allocator)
	e.graphs = make([dynamic]record.Term_ID, allocator)
	// The EXISTS sub-plans go first, and in the order they were registered
	// — a nested one before the one around it — because collect_all runs in
	// node order: a MINUS's right side is collected with its filters
	// applied, so what those filters' EXISTS collect has to be there first.
	e.exists_roots = make([dynamic]int, allocator)
	for sub in exists_plans {
		append(&e.exists_roots, build_node(e, sub))
	}
	e.root = build_node(e, plan)
	detach_project(e, e.root)
	// The walk never needs more frames than there are nodes, and a
	// nested EXISTS walk shares the stack with the walk that asked for
	// it — hence the doubling rather than a fresh allocation per call.
	e.stack = make([dynamic][2]int, 0, 2 * len(e.nodes) + 2, allocator)
	// The self-pointer an expression's EXISTS runs back through. It is
	// why an Exec must not be copied after exec_init — already true (the
	// operators hold indices into its own arrays), and now stated once
	// more.
	e.expr.exec = e
	e.expr.exists_nodes = exists_nodes
}

// exec_set_base gives the execution the query's base IRI. IRI() is the
// only function that needs it, and it needs it at evaluation time
// rather than at translation — the reference it resolves is a value the
// query computed, not one the parser saw.
exec_set_base :: proc(e: ^Exec, base: string) {
	expr_context_set_base(&e.expr, base)
}

// exec_destroy frees the operator tree, closes every iterator a run left
// open, and releases the terms the query computed. It does not free the
// plan the tree was built from: the plan is the caller's, and outlives
// the execution by exactly the length of a plan_destroy call.
exec_destroy :: proc(e: ^Exec) {
	// The blocking operators own group tables and sort keys, which the
	// shared loop below cannot free without knowing which node kind they
	// belong to.
	for i in 0 ..< len(e.nodes) {
		blocking_reset(e, i)
	}
	for &node in e.nodes {
		delete(node.groups)
		delete(node.group_index)
		delete(node.sort_keys)
		delete(node.key_values, e.allocator)
		delete(node.key_direct, e.allocator)
		strings.builder_destroy(&node.key_builder)
	}
	for &node in e.nodes {
		// No iterator to close: a record.Scan is a view over a
		// permutation window and holds nothing — where a kvstore cursor
		// had to be closed before its transaction ended, this one is
		// released by forgetting it. `iter_open` survives because the
		// executor still needs to know whether a depth has been started.
		delete(node.iters, e.allocator)
		delete(node.iter_open, e.allocator)
		delete(node.bound_backing, e.allocator)
		delete(node.bound_slots, e.allocator)
		delete(node.bound_count, e.allocator)
		delete(node.keep, e.allocator)
		delete(node.masked, e.allocator)
		delete(node.compared, e.allocator)
		delete(node.compared_row, e.allocator)
		delete(node.saved, e.allocator)
		for stored in node.rows {
			delete(stored, e.allocator)
		}
		delete(node.rows)
		delete(node.set_slots)
		for key in node.seen {
			delete(key, e.allocator)
		}
		delete(node.seen)
		delete(node.graph_seen)
		delete(node.graph_list)
		delete(node.path_starts)
		delete(node.path_result)
		delete(node.path_queue)
		delete(node.path_step_out)
		delete(node.path_seen)
		delete(node.path_expanded)
		delete(node.path_nodes)
	}
	delete(e.nodes)
	delete(e.exists_roots)
	delete(e.graphs)
	delete(e.stack)
	delete(e.work, e.allocator)
	expr_context_destroy(&e.expr)
	for term in e.computed {
		rdf.destroy_term(term, e.allocator)
	}
	delete(e.computed)
	for key in e.computed_index {
		delete(key, e.allocator)
	}
	delete(e.computed_index)
	strings.builder_destroy(&e.computed_key)
	e^ = {}
}

// build_node appends the operator for a plan node and returns its index.
// Children are built first, so a node's input index is always lower than
// its own — the tree is stored bottom-up.
@(private = "file")
build_node :: proc(e: ^Exec, plan: Plan) -> int {
	start := len(e.nodes)
	node := Exec_Node {
		input = -1,
		right = -1,
	}
	switch v in plan {
	case ^Plan_Nothing:
		node.kind = .Nothing
	case ^Plan_Unit:
		node.kind = .Unit
	case ^Plan_BGP:
		node.kind = .BGP
		node.bgp = v
		depth := len(v.order)
		node.iters = make([]record.Scan, depth, e.allocator)
		node.iter_open = make([]bool, depth, e.allocator)
		node.bound_count = make([]int, depth, e.allocator)
		bind_bound_slots(e, &node, depth, 4 + 3 * len(v.shapes))
	case ^Plan_NPS:
		node.kind = .NPS
		node.nps = v
		node.iters = make([]record.Scan, 1, e.allocator)
		node.iter_open = make([]bool, 1, e.allocator)
		node.bound_count = make([]int, 1, e.allocator)
		bind_bound_slots(e, &node, 1, 4)
	case ^Plan_Path:
		node.kind = .Path
		node.path = v
		// The step is built as a child so that node_reset covers it and so
		// that its nodes are laid out below this one, but it is not an
		// input: start_child never descends into it, and the traversal runs
		// it itself, one frontier node at a time.
		node.input = build_node(e, v.step)
		node.set_slots = make([dynamic]int, e.allocator)
		node.path_starts = make([dynamic]record.Term_ID, e.allocator)
		node.path_result = make([dynamic]record.Term_ID, e.allocator)
		node.path_queue = make([dynamic]record.Term_ID, e.allocator)
		node.path_step_out = make([dynamic]record.Term_ID, e.allocator)
		node.path_seen = make(map[record.Term_ID]bool, e.allocator)
		node.path_expanded = make(map[record.Term_ID]bool, e.allocator)
		node.path_nodes = make(map[record.Term_ID]bool, e.allocator)
		// A ground endpoint the store does not hold is still an endpoint:
		// the zero-length path binds it to itself whether or not the data
		// has ever mentioned it. So it gets a name of the engine's own,
		// exactly as a VALUES cell naming an unknown term does — and, like
		// that name, it must never reach a match pattern, which is what the
		// synthetic check in the traversal is for.
		for end in ([2]^Plan_Path_End{&v.subject, &v.object}) {
			if !end.absent || end.term == nil {
				continue
			}
			end.id = computed_id(e, rdf.clone_term(end.term, e.allocator))
			end.absent = false
		}
	case ^Plan_Project:
		node.kind = .Project
		node.input = build_node(e, v.input)
		node.keep = make([]bool, e.width, e.allocator)
		for slot in v.slots {
			node.keep[slot] = true
		}
		node.masked = make([]record.Term_ID, e.width, e.allocator)
		node.saved = make([]record.Term_ID, e.width, e.allocator)
	case ^Plan_Distinct:
		node.kind = .Distinct
		node.input = build_node(e, v.input)
		node.seen = make(map[string]bool, e.allocator)
		compare_slots(e, &node, v.graph.slot)
	case ^Plan_Slice:
		node.kind = .Slice
		node.input = build_node(e, v.input)
		node.start = v.start if v.start > 0 else 0
		node.length = v.length
	case ^Plan_Filter:
		node.kind = .Filter
		node.input = build_node(e, v.input)
		node.conditions = v.conditions[:]
	case ^Plan_Union:
		node.kind = .Union
		node.input = build_node(e, v.left)
		node.right = build_node(e, v.right)
		// The bindings in force when the union starts, so the right branch
		// begins where the left one did. See start_child.
		node.saved = make([]record.Term_ID, e.width, e.allocator)
	case ^Plan_Left_Join:
		node.kind = .Left_Join
		node.input = build_node(e, v.left)
		node.right = build_node(e, v.right)
		node.conditions = v.conditions[:]
		node.saved = make([]record.Term_ID, e.width, e.allocator)
	case ^Plan_Minus:
		node.kind = .Minus
		node.input = build_node(e, v.left)
		node.right = build_node(e, v.right)
	case ^Plan_Join:
		node.kind = .Join
		node.input = build_node(e, v.left)
		node.right = build_node(e, v.right)
		node.saved = make([]record.Term_ID, e.width, e.allocator)
	case ^Plan_Extend:
		node.kind = .Extend
		node.input = build_node(e, v.input)
		node.bind_slots = v.slots[:]
		node.bind_exprs = v.exprs[:]
	case ^Plan_Table:
		node.kind = .Table
		node.table = v
		node.set_slots = make([dynamic]int, e.allocator)
		// A cell naming a term the store does not hold still binds it —
		// VALUES supplies bindings, and a binding to a term the data
		// lacks simply matches nothing later. So the term gets a name of
		// the engine's own, exactly as a computed BIND value does. The
		// plan is resolved in place, which is safe because a plan backs
		// one execution.
		for &row in v.rows {
			for &cell in row {
				if !cell.absent || cell.term == nil {
					continue
				}
				cell.id = computed_id(e, rdf.clone_term(cell.term, e.allocator))
				cell.bound = true
				cell.absent = false
			}
		}
	case ^Plan_Materialized:
		node.kind = .Materialized
		node.input = build_node(e, v.input)
		detach_project(e, node.input)
		node.recollect = v.correlated
		if v.correlated {
			// The bindings it collects inside, to put back once it has. See
			// the Materialized case of consume.
			node.saved = make([]record.Term_ID, e.width, e.allocator)
		}
		node.rows = make([dynamic][]record.Term_ID, e.allocator)
		node.set_slots = make([dynamic]int, e.allocator)
	case ^Plan_Group:
		node.kind = .Group
		node.group = v
		node.input = build_node(e, v.input)
		node.groups = make([dynamic]Group_State, e.allocator)
		node.group_index = make(map[string]int, e.allocator)
		node.rows = make([dynamic][]record.Term_ID, e.allocator)
		node.key_builder = strings.builder_make(e.allocator)
		node.key_values = make([]Value, len(v.keys), e.allocator)
		node.key_direct = make([]record.Term_ID, len(v.keys), e.allocator)
		for aggregate in v.aggregates {
			if aggregate.agg.star && aggregate.agg.is_distinct {
				// A group is evaluated one graph at a time, so the graph is
				// the same for every solution and need not be compared.
				compare_slots(e, &node, -1)
				break
			}
		}
		// The bindings in force when the group starts collecting. A
		// group's own solution is its keys and its aggregates; everything
		// else in the answer is whatever was already bound around it, and
		// snapshotting is how that survives an input that binds and
		// unbinds its way through a million solutions.
		node.saved = make([]record.Term_ID, e.width, e.allocator)
	case ^Plan_Order:
		node.kind = .Order
		node.order = v
		node.input = build_node(e, v.input)
		node.rows = make([dynamic][]record.Term_ID, e.allocator)
		node.sort_keys = make([dynamic][]Sort_Key, e.allocator)
	case ^Plan_Graph_Scan:
		node.kind = .Graph_Scan
		node.graph_slot = v.slot
		node.graph_seen = make(map[record.Term_ID]bool, e.allocator)
		node.graph_list = make([dynamic]record.Term_ID, e.allocator)
		node.iters = make([]record.Scan, 1, e.allocator)
		node.iter_open = make([]bool, 1, e.allocator)
		node.bound_count = make([]int, 1, e.allocator)
		bind_bound_slots(e, &node, 1, 4)
		node.set_slots = make([dynamic]int, e.allocator)
	case ^Plan_Graph_Bind:
		node.kind = .Graph_Bind
		node.graph_slot = v.graph
		node.graph_var = v.slot
		node.input = build_node(e, v.input)
		node.set_slots = make([dynamic]int, e.allocator)
	}
	node.subtree_start = start
	append(&e.nodes, node)
	return len(e.nodes) - 1
}

// detach_project marks the projection a solution leaves a plan through, if
// it has one, as one whose working row nobody goes on from (see
// Exec_Node.detached). DISTINCT and LIMIT read only the row they are
// handed, so it may sit below those.
@(private = "file")
detach_project :: proc(e: ^Exec, root: int) {
	at := root
	for e.nodes[at].kind == .Distinct || e.nodes[at].kind == .Slice {
		at = e.nodes[at].input
	}
	if e.nodes[at].kind == .Project {
		e.nodes[at].detached = true
	}
}

// compare_slots picks what DISTINCT compares two solutions by: the query's
// variables, and the slot of the graph around it if it has one (see
// Plan_Distinct).
@(private = "file")
compare_slots :: proc(e: ^Exec, node: ^Exec_Node, graph: int) {
	compared := make([dynamic]int, 0, e.width, e.allocator)
	for internal, slot in e.expr.slots.internal {
		if !internal || slot == graph {
			append(&compared, slot)
		}
	}
	node.compared = make([]int, len(compared), e.allocator)
	copy(node.compared, compared[:])
	delete(compared)
	node.compared_row = make([]record.Term_ID, len(node.compared), e.allocator)
}

// compared_part is a solution reduced to what it is compared by, in a
// buffer the next one reuses.
@(private = "file")
compared_part :: proc(node: ^Exec_Node, row: []record.Term_ID) -> []record.Term_ID {
	for slot, i in node.compared {
		node.compared_row[i] = row[slot]
	}
	return node.compared_row
}

// bind_bound_slots allocates the per-depth record of what a matching
// operator bound: one row of `width` slot indices per depth, in one
// backing array so releasing a depth is a walk over contiguous memory.
@(private = "file")
bind_bound_slots :: proc(e: ^Exec, node: ^Exec_Node, depth: int, width: int) {
	node.bound_backing = make([]int, depth * width, e.allocator)
	node.bound_slots = make([][]int, depth, e.allocator)
	for d in 0 ..< depth {
		node.bound_slots[d] = node.bound_backing[d * width:][:width]
	}
}

// exec_next yields the next solution, or ok=false when the plan is
// exhausted. The returned row is indexed by variable slot, holds
// UNBOUND where a variable is unbound, and is valid only until the
// next call — a consumer that keeps a solution copies it.
//
// **ok=false is final**, and that is the plan's doing rather than this
// procedure's (SPARQL-T-0055): the operator that finished carries the
// state, so a caller that pulls again is refused by the root of its own
// plan whatever that plan is. The budget check below is the same
// refusal one level up and is not the same check — a run cut *after* it
// produced a row leaves the root unfinished, and a second call must not
// reach collect_all and the store.
exec_next :: proc(
	e: ^Exec,
) -> (
	row: []record.Term_ID,
	ok: bool,
) {
	// **The budget is checked on both sides of the walk**
	// (SPARQL-T-0053). Before, because a cut query stays cut and must
	// not touch the store again. After, because `run` is re-entrant: a
	// budget reached inside an EXISTS or a MINUS makes that sub-plan
	// report "no solution", which the operator above would read as an
	// ordinary answer and could build a solution from. That solution is
	// not one this query has established, so it never leaves here.
	if e.budget.stop != .None {
		return nil, false
	}
	collect_all(e)
	row, ok = run(e, e.root)
	if e.budget.stop != .None {
		return nil, false
	}
	return row, ok
}

// collect_all runs the sub-plans whose solutions must be gathered before
// the query does — MINUS's right side and a subquery, both of which are
// evaluated independently of the enclosing solution and so cannot be
// probed with its bindings.
//
// It happens once, before any run, and in node order. Nodes are stored
// bottom-up, so a materialized plan nested inside another is collected
// first, and nothing here ever re-enters the driver it is called from.
@(private = "file")
collect_all :: proc(
	e: ^Exec,
) {
	for i in 0 ..< len(e.nodes) {
		if e.nodes[i].kind != .Materialized || e.nodes[i].collected || e.nodes[i].recollect {
			continue
		}
		e.nodes[i].collected = true
		for &slot in e.work {
			slot = UNBOUND
		}
		for {
			produced, more := run(e, e.nodes[i].input)
			if !more {
				break
			}
			append(&e.nodes[i].rows, slice_clone(produced, e.allocator))
		}
		for &slot in e.work {
			slot = UNBOUND
		}
	}
}

@(private = "file")
slice_clone :: proc(source: []record.Term_ID, allocator: runtime.Allocator) -> []record.Term_ID {
	out := make([]record.Term_ID, len(source), allocator)
	copy(out, source)
	return out
}

// run is the tree walk: a stack of (node, child) pairs and two phases.
// Pulling, it descends to whichever child the node wants next until it
// reaches something that produces on its own. Delivering, it hands the
// produced solution back up, giving each operator on the path its turn
// to transform it, reject it, or ask its child for another.
//
// It is a loop rather than recursion because a generic procedure taking
// compile-time procedure constants cannot call itself without hanging
// the compiler (SPARQL-T-0011). The shape it forces — an operator says
// which child it wants next instead of calling into one — is what makes
// the two-input operators expressible at all.
@(private = "file")
run :: proc(
	e: ^Exec,
	root: int,
) -> (
	row: []record.Term_ID,
	ok: bool,
) {
	// The walk is re-entrant: an EXISTS evaluated mid-solution runs its
	// own sub-plan on this same stack, above whatever the outer walk has
	// pushed. So the base is where this walk started, not zero.
	base := len(e.stack)
	at := root
	pulling := true

	for {
		if pulling {
			// **A node that has finished stays finished**
			// (SPARQL-T-0055). This is the one place the third state is
			// read, and it stands ahead of `start_child` so that a
			// finished node is neither descended into nor asked to
			// produce -- an exhausted BGP would otherwise re-open its
			// deepest scan and a `Slice` at its LIMIT would re-enter its
			// input. At the root it is what makes an exhausted *query*
			// stay exhausted, which is the caller-visible half.
			if e.nodes[at].exhausted {
				row, ok = nil, false
				pulling = false
				continue
			}
			child := start_child(e, at)
			if child < 0 {
				row, ok = source_next(e, at)
				// A source has one kind of `false` and it is the terminal
				// one: it produces or it is spent.
				if !ok {
					e.nodes[at].exhausted = true
				}
				pulling = false
				continue
			}
			append(&e.stack, [2]int{at, child})
			at = child
			continue
		}

		if len(e.stack) == base {
			return row, ok
		}
		frame := pop(&e.stack)
		parent, from := frame[0], frame[1]
		next_row, next_ok, want := consume(e, parent, from, row, ok)
		if want >= 0 {
			append(&e.stack, [2]int{parent, want})
			at = want
			pulling = true
			continue
		}
		// **`false` from an operator is not exhaustion; `false` with no
		// next child is.** `want >= 0` above is a continuation -- "I have
		// nothing yet, pull that one" -- and a correlated join hands
		// control to its right side exactly that way, so marking every
		// `false` would retire a join the first time it started its
		// right side and lose rows rather than repeat them. Only the
		// branch below is an operator saying it is done.
		if !next_ok {
			e.nodes[parent].exhausted = true
		}
		at = parent
		row, ok = next_row, next_ok
	}
}

// start_child says which input a node wants a solution from, or -1 when
// it produces one itself.
@(private = "file")
start_child :: proc(e: ^Exec, at: int) -> int {
	node := &e.nodes[at]
	#partial switch node.kind {
	case .Path:
		// A path node has an input — its step sub-plan — but the driver
		// must never pull from it. The step is run inside the traversal,
		// once per frontier node, with the traversal's own bindings in
		// place; descending into it here would hand its raw solutions to
		// whatever asked for a path.
		return -1
	case .Union:
		if node.phase != .Need_Left {
			return node.right
		}
		// The bindings the union runs inside. Both branches have to see
		// them and only them, and the left branch may leave the working
		// row in any state at all: a blocking operator replays a whole row
		// over it, and a LIMIT can stop the branch without its operators
		// ever being asked to release what they bound. So the state is
		// snapshotted here and restored when the right branch starts.
		if !node.started {
			node.started = true
			copy(node.saved, e.work)
		}
		return node.input
	case .Left_Join, .Join:
		return node.input if node.phase == .Need_Left else node.right
	case .Extend:
		// What this bound for the last solution is not in scope below it,
		// and there it can be read: a MINUS there may use the same name.
		if node.started {
			for slot in node.bind_slots {
				e.work[slot] = UNBOUND
			}
		}
		node.started = true
	case .Project:
		if node.detached {
			return node.input
		}
		if !node.started {
			node.started = true
			copy(node.masked, e.work)
		}
		if node.out {
			node.out = false
			copy(e.work, node.saved)
		}
	case .Materialized:
		// A materialized node has an input, but only so collect_all knows
		// what to run. During the query it is a source: descending into
		// it would evaluate the sub-plan again, correlated — the exact
		// thing materializing it was meant to prevent.
		//
		// The correlated one is the exception, and collects here instead:
		// its whole point is to be re-evaluated inside the enclosing
		// solution, which is only knowable once there is one.
		if !node.recollect || node.collected {
			return -1
		}
		if !node.started {
			node.started = true
			copy(node.saved, e.work)
		}
	case .Graph_Bind:
		// Entering the operator hands the enclosing ?g, if there is one,
		// down to the graph position the body matches in: §18.5's join
		// with Ω(?g→i) done before the scan instead of after it, which is
		// what keeps `?d :graph ?g . GRAPH ?g { … }` an index probe.
		// Nothing is pushed down when ?g is unbound, and then the body
		// enumerates and the join happens on the way out.
		if !node.started {
			node.started = true
			node.graph_outer = e.work[node.graph_var]
			e.work[node.graph_slot] = node.graph_outer
		}
		// Whatever the last solution bound ?g to is this operator's own
		// doing, and the body about to run must not see it.
		release_set_slots(e, node)
	case .Group, .Order:
		// A blocking operator is an input-driven node until its input runs
		// out and a source afterwards. Collecting lazily, here, rather
		// than up front in collect_all is what lets one be re-run: a GROUP
		// BY under GRAPH ?g has to answer once per graph, and a node whose
		// answers were computed before the query started could not.
		if node.collected {
			return -1
		}
		if !node.started {
			node.started = true
			if node.kind == .Group {
				copy(node.saved, e.work)
			}
		}
	}
	return node.input
}

// source_next produces from a node with no input of its own: a basic
// graph pattern, the unit table, the empty plan, or a stored solution
// sequence (VALUES, or a materialized sub-plan).
@(private = "file")
source_next :: proc(
	e: ^Exec,
	at: int,
) -> (
	row: []record.Term_ID,
	ok: bool,
) {
	node := &e.nodes[at]
	#partial switch node.kind {
	case .Nothing:
		return nil, false
	case .Unit:
		if node.produced_unit {
			return nil, false
		}
		node.produced_unit = true
		return e.work, true
	case .BGP:
		return bgp_next(e, at)
	case .NPS:
		return nps_next(e, at)
	case .Path:
		return path_next(e, at)
	case .Table:
		return table_next(e, at)
	case .Materialized:
		return stored_next(e, at)
	case .Graph_Scan:
		return graph_scan_next(e, at)
	case .Group, .Order:
		return replay_next(e, at)
	}
	return nil, false
}

// replay_next hands out one of a blocking operator's collected answers.
// Unlike stored_next it *replaces* the working row rather than merging
// into it: a group's or a sorted sequence's solution is complete in
// itself, and the row it was built from is gone.
@(private = "file")
replay_next :: proc(e: ^Exec, at: int) -> (row: []record.Term_ID, ok: bool) {
	if !budget_tick(&e.budget) {
		return nil, false
	}
	node := &e.nodes[at]
	if node.row_at >= len(node.rows) {
		return nil, false
	}
	copy(e.work, node.rows[node.row_at])
	node.row_at += 1
	return e.work, true
}

// graph_scan_next yields each named graph once. It reads every quad to
// do it, which is the cost of the store having no way to be asked what
// graphs it holds; the seen-set keeps the answer a set. A slot bound
// before it starts is answered by one probe instead (below), and a scan
// that starts after another has finished replays what that one found
// (Exec.graphs).
@(private = "file")
graph_scan_next :: proc(
	e: ^Exec,
	at: int,
) -> (
	row: []record.Term_ID,
	ok: bool,
) {
	node := &e.nodes[at]
	// What this scan bound last is its own doing, and must not read as a
	// binding from around it.
	release_set_slots(e, node)
	if !node.iter_open[0] {
		// The slot may already be bound — by a VALUES row, by an
		// enclosing solution, or, in front of a path, by the triple
		// patterns of the same GRAPH body — and then the one graph it
		// names is the whole answer if it exists. That is one probe, where
		// reading every quad to meet it would cost a scan of the store
		// per path run.
		current := e.work[node.graph_slot]
		if current != UNBOUND {
			if node.started {
				return nil, false
			}
			node.started = true
			if !graph_exists(e, current) {
				return nil, false
			}
			return e.work, true
		}
		if e.graphs_known {
			if node.row_at >= len(e.graphs) || !budget_tick(&e.budget) {
				return nil, false
			}
			e.work[node.graph_slot] = e.graphs[node.row_at]
			append(&node.set_slots, node.graph_slot)
			node.row_at += 1
			return e.work, true
		}
		node.iters[0] = match_open(e, MATCH_ALL)
		node.iter_open[0] = true
	}
	for {
		quad, more := match_next(e, &node.iters[0])
		if !more {
			node.iter_open[0] = false
			// A scan the budget cut short has not met every graph.
			if !e.graphs_known && e.budget.stop == .None {
				e.graphs_known = true
				append(&e.graphs, ..node.graph_list[:])
			}
			return nil, false
		}
		graph := quad[QUAD_G]
		// **A fact's G, not a pattern's**, so the default graph is the
		// stored 0 and never DEFAULT_GRAPH (SPARQL-T-0031 par. 4). The
		// same bits are also UNBOUND, which is why this is a named
		// constant: skipping the default graph here is what keeps a row
		// slot from being "bound" to the value that means unbound, and
		// GRAPH ?g ranges over the named graphs alone in any case.
		if graph == STORED_DEFAULT_GRAPH || graph in node.graph_seen {
			continue
		}
		node.graph_seen[graph] = true
		append(&node.graph_list, graph)
		e.work[node.graph_slot] = graph
		append(&node.set_slots, node.graph_slot)
		return e.work, true
	}
}

// graph_exists reports whether a named graph holds any fact this query
// may read. A term the engine named itself is in no graph, and its id is
// in a space the store must never be shown. (The default graph cannot be
// asked about: its stored id is UNBOUND, so no bound slot names it.)
@(private = "file")
graph_exists :: proc(e: ^Exec, graph: record.Term_ID) -> bool {
	if is_synthetic(graph) {
		return false
	}
	it := match_open(e, Match_Pattern{WILDCARD, WILDCARD, WILDCARD, graph})
	_, found := match_next(e, &it)
	return found
}

// **The budget's other tick lives in these three** (SPARQL-T-0053).
// `match_next` alone would miss a plan that spins without ever touching
// the store — a join over two materialized sub-plans, a VALUES block
// crossed with itself, a huge OFFSET over a sorted sequence — because
// those answer from memory the executor already holds. Every other
// source reaches the store and is counted there, and the driver walk
// cannot spin without asking one of them, so between the four sites
// there is no loop in the engine that runs long without ticking.
//
// Putting it here rather than in `source_next` or in the driver loop is
// what makes the check free on the queries that do not hit it: the
// hottest path in the package now pays exactly the one tick in
// `match_next` that it was always going to pay, and a source that reads
// no store pays the tick it would otherwise have dodged. The driver
// version of this cost 6–9% of a counting loop, measured.
//
// table_next and stored_next share a rule that is easy to miss: a stored
// row is *merged* into the current solution, not written over it. Where
// the row and the current bindings disagree the row does not apply at
// all — which is what makes a VALUES block or a materialized sub-plan
// join correctly with whatever is already bound rather than clobbering
// it.
@(private = "file")
table_next :: proc(e: ^Exec, at: int) -> (row: []record.Term_ID, ok: bool) {
	if !budget_tick(&e.budget) {
		return nil, false
	}
	node := &e.nodes[at]
	for node.row_at < len(node.table.rows) {
		release_set_slots(e, node)
		source := node.table.rows[node.row_at]
		node.row_at += 1
		if merge_cells(e, node, source[:]) {
			return e.work, true
		}
	}
	release_set_slots(e, node)
	return nil, false
}

@(private = "file")
merge_cells :: proc(e: ^Exec, node: ^Exec_Node, cells: []Plan_Table_Cell) -> bool {
	for cell in cells {
		if cell.absent {
			// The cell names a term the store does not hold, so nothing
			// can match it and the row contributes nothing. This is not
			// UNDEF, which contributes a solution that simply leaves the
			// variable unbound.
			release_set_slots(e, node)
			return false
		}
		if !cell.bound || cell.slot < 0 {
			continue
		}
		current := e.work[cell.slot]
		if current != UNBOUND {
			if current != cell.id {
				release_set_slots(e, node)
				return false
			}
			continue
		}
		e.work[cell.slot] = cell.id
		append(&node.set_slots, cell.slot)
	}
	return true
}

@(private = "file")
stored_next :: proc(e: ^Exec, at: int) -> (row: []record.Term_ID, ok: bool) {
	if !budget_tick(&e.budget) {
		return nil, false
	}
	node := &e.nodes[at]
	for node.row_at < len(node.rows) {
		release_set_slots(e, node)
		stored := node.rows[node.row_at]
		node.row_at += 1
		if merge_row(e, node, stored) {
			return e.work, true
		}
	}
	release_set_slots(e, node)
	return nil, false
}

@(private = "file")
merge_row :: proc(e: ^Exec, node: ^Exec_Node, stored: []record.Term_ID) -> bool {
	for value, slot in stored {
		if value == UNBOUND {
			continue
		}
		current := e.work[slot]
		if current != UNBOUND {
			if current != value {
				release_set_slots(e, node)
				return false
			}
			continue
		}
		e.work[slot] = value
		append(&node.set_slots, slot)
	}
	return true
}

@(private = "file")
release_set_slots :: proc(e: ^Exec, node: ^Exec_Node) {
	for slot in node.set_slots {
		e.work[slot] = UNBOUND
	}
	clear(&node.set_slots)
}

// consume gives one operator its turn on the solution a child produced.
// The returned child index is what the operator wants next: -1 to stop
// (emitting the returned row, or exhausted), otherwise the child to pull
// from again.
@(private = "file")
consume :: proc(
	e: ^Exec,
	at: int,
	from: int,
	row: []record.Term_ID,
	have: bool,
) -> (
	out: []record.Term_ID,
	ok: bool,
	want: int,
) {
	node := &e.nodes[at]
	#partial switch node.kind {
	case .Project:
		if node.detached {
			if !have {
				return nil, false, -1
			}
			for value, slot in row {
				node.masked[slot] = value if node.keep[slot] else UNBOUND
			}
			return node.masked, true, -1
		}
		if !have {
			copy(e.work, node.masked)
			return nil, false, -1
		}
		node.out = true
		copy(node.saved, e.work)
		for keep, slot in node.keep {
			if !keep {
				e.work[slot] = node.masked[slot]
			}
		}
		return e.work, true, -1

	case .Distinct:
		if !have {
			return nil, false, -1
		}
		key := row_key(compared_part(node, row), e.allocator)
		if key in node.seen {
			delete(key, e.allocator)
			return nil, false, node.input
		}
		node.seen[key] = true
		return row, true, -1

	case .Slice:
		if !have {
			return nil, false, -1
		}
		if node.skipped < node.start {
			node.skipped += 1
			return nil, false, node.input
		}
		if node.length >= 0 && node.emitted >= node.length {
			// The input is stopped short of its end, and what it had bound
			// has to be released here: left for whichever reset comes next,
			// the slots would by then be someone else's.
			node_reset(e, node.input)
			return nil, false, -1
		}
		node.emitted += 1
		return row, true, -1

	case .Filter:
		if !have {
			return nil, false, -1
		}
		if !conditions_hold(e, node.conditions, row) {
			// A condition that errors drops the solution exactly as a
			// false one does — FILTER's error-as-false rule.
			return nil, false, node.input
		}
		return row, true, -1

	case .Extend:
		if !have {
			return nil, false, -1
		}
		e.expr.row = row
		expr_context_new_solution(&e.expr)
		for slot, i in node.bind_slots {
			// An expression that errors leaves its variable unbound.
			e.work[slot] = UNBOUND
			value := expr_eval(&e.expr, node.bind_exprs[i])
			if id, bindable := bindable_id(e, value); bindable {
				e.work[slot] = id
			}
			expr_context_release(&e.expr)
		}
		return row, true, -1

	case .Union:
		if have {
			return row, true, -1
		}
		if node.phase == .Need_Left {
			// The left side is spent; start the right, on the bindings the
			// union began with rather than on whatever the left branch
			// left behind (see start_child).
			node.phase = .Pull_Right
			node_reset(e, node.input)
			copy(e.work, node.saved)
			node_reset(e, node.right)
			return nil, false, node.right
		}
		return nil, false, -1

	case .Left_Join:
		return left_join_step(e, at, from, row, have)

	case .Join:
		return join_step(e, at, from, row, have)

	case .Materialized:
		// Only the correlated one reaches here; the ordinary one is a
		// source and never pulls from its input during the query.
		if have {
			append(&node.rows, slice_clone(row, e.allocator))
			return nil, false, node.input
		}
		node.collected = true
		// The sub-plan may have left the working row in any state at all —
		// a sort or a group replays whole rows over it, and a LIMIT stops
		// its input without asking it to release what it bound — and the
		// collected solutions are merged into that row. Left as it was,
		// only those agreeing with the last one would be.
		node_reset(e, node.input)
		copy(e.work, node.saved)
		out, ok = stored_next(e, at)
		return out, ok, -1

	case .Group:
		if have {
			group_accumulate(e, at, row)
			return nil, false, node.input
		}
		group_finish(e, at)
		node.collected = true
		out, ok = replay_next(e, at)
		return out, ok, -1

	case .Order:
		if have {
			order_collect(e, at, row)
			return nil, false, node.input
		}
		order_finish(e, at)
		node.collected = true
		out, ok = replay_next(e, at)
		return out, ok, -1

	case .Minus:
		if !have {
			return nil, false, -1
		}
		if minus_excluded(e, node.right, row) {
			return nil, false, node.input
		}
		return row, true, -1

	case .Graph_Bind:
		// §18.5's Join(eval(D(D[i]), P), Ω(?g→i)), one solution at a time.
		if !have {
			return nil, false, -1
		}
		if node.graph_outer != UNBOUND {
			// ?g came in bound, so the graph was pushed down and every
			// solution the body produced is already in it.
			return row, true, -1
		}
		graph := row[node.graph_slot]
		found := row[node.graph_var]
		if found == UNBOUND {
			// The body did not bind ?g, so the join binds it. The graph is
			// always there to bind it to: plan building sees to it that
			// every solution of the body has one (graph_bind in plan.odin).
			row[node.graph_var] = graph
			if graph != UNBOUND {
				e.work[node.graph_var] = graph
				append(&node.set_slots, node.graph_var)
			}
			return row, true, -1
		}
		if graph != UNBOUND && found != graph {
			// The body bound ?g from a subject, predicate or object, and
			// it is not the graph the solution was found in. Ω(?g→i) and
			// the solution are incompatible, so there is no join.
			return nil, false, node.input
		}
		return row, true, -1
	}
	return row, have, -1
}

// group_accumulate folds one solution into its group, creating the group
// on first sight (§18.5.1's Group and Aggregation, run as one pass).
//
// The key is the concatenation of the grouping expressions' values,
// written as the RDF terms they would bind — see value_key for why term
// identity and not value equality decides the partition.
@(private = "file")
group_accumulate :: proc(e: ^Exec, at: int, row: []record.Term_ID) {
	node := &e.nodes[at]
	plan := node.group
	e.expr.row = row
	expr_context_new_solution(&e.expr)

	strings.builder_reset(&node.key_builder)
	for key, i in plan.keys {
		if key.source >= 0 {
			// A bare variable never leaves the ID space.
			node.key_direct[i] = row[key.source]
			id_key(&node.key_builder, node.key_direct[i])
			continue
		}
		node.key_values[i] = expr_eval(&e.expr, key.expr)
		value_key(&node.key_builder, node.key_values[i])
	}
	index, found := node.group_index[strings.to_string(node.key_builder)]
	if !found {
		index = len(node.groups)
		state := Group_State {
			key_ids = make([]record.Term_ID, len(plan.keys), e.allocator),
			accums  = make([]Agg_Accum, len(plan.aggregates), e.allocator),
		}
		for key, i in plan.keys {
			state.key_ids[i] = UNBOUND
			if key.source >= 0 {
				state.key_ids[i] = node.key_direct[i]
			} else if id, bindable := bindable_id(e, node.key_values[i]); bindable {
				state.key_ids[i] = id
			}
		}
		for aggregate, i in plan.aggregates {
			agg_accum_init(&state.accums[i], aggregate.agg, e.allocator)
		}
		append(&node.groups, state)
		node.group_index[strings.clone(strings.to_string(node.key_builder), e.allocator)] = index
	}

	state := &node.groups[index]
	for aggregate, i in plan.aggregates {
		if aggregate.agg.star {
			// COUNT(*) counts every solution and compares none.
			compared := compared_part(node, row) if aggregate.agg.is_distinct else row
			agg_accum_row(&state.accums[i], compared)
			continue
		}
		agg_accum_value(&state.accums[i], expr_eval(&e.expr, aggregate.agg.expr))
	}
	expr_context_release(&e.expr)
}

// group_finish turns the accumulators into the solutions the operator
// will hand out, and then releases them.
@(private = "file")
group_finish :: proc(e: ^Exec, at: int) {
	node := &e.nodes[at]
	plan := node.group
	if len(plan.keys) == 0 && len(node.groups) == 0 {
		// §18.2.4.1's implicit grouping: an aggregate with no GROUP BY
		// puts every solution in one group, and that group is there even
		// when no solution was. COUNT over a pattern that matches nothing
		// is 0, not no answer at all.
		state := Group_State {
			key_ids = make([]record.Term_ID, 0, e.allocator),
			accums  = make([]Agg_Accum, len(plan.aggregates), e.allocator),
		}
		for aggregate, i in plan.aggregates {
			agg_accum_init(&state.accums[i], aggregate.agg, e.allocator)
		}
		append(&node.groups, state)
	}
	for &state in node.groups {
		out := slice_clone(node.saved, e.allocator)
		for key, i in plan.keys {
			if key.slot >= 0 {
				out[key.slot] = state.key_ids[i]
			}
		}
		for aggregate, i in plan.aggregates {
			value, owned := agg_accum_value_of(&state.accums[i], e.allocator)
			if id, bindable := bindable_id(e, value); bindable {
				out[aggregate.slot] = id
			}
			if owned != "" {
				delete(owned, e.allocator)
			}
		}
		append(&node.rows, out)
	}
	group_release(e, at)
}

// group_release frees the accumulators and the group table. The answers
// have already been rendered into rows, and an accumulator holds copies
// of terms that nothing needs once they have.
@(private = "file")
group_release :: proc(e: ^Exec, at: int) {
	node := &e.nodes[at]
	for &state in node.groups {
		for &accum in state.accums {
			agg_accum_destroy(&accum)
		}
		delete(state.key_ids, e.allocator)
		delete(state.accums, e.allocator)
	}
	clear(&node.groups)
	for key in node.group_index {
		delete(key, e.allocator)
	}
	clear(&node.group_index)
}

// order_collect keeps one solution and the sort keys it will be ordered
// by. The keys are materialized here, once per solution, rather than in
// the comparator — a sort asks about a row O(log n) times, and an
// expression evaluated that often would be the cost of the operator.
@(private = "file")
order_collect :: proc(e: ^Exec, at: int, row: []record.Term_ID) {
	node := &e.nodes[at]
	plan := node.order
	append(&node.rows, slice_clone(row, e.allocator))
	keys := make([]Sort_Key, len(plan.conditions), e.allocator)
	e.expr.row = row
	expr_context_new_solution(&e.expr)
	for condition, i in plan.conditions {
		keys[i] = sort_key_of(e, expr_eval(&e.expr, condition.expr))
	}
	expr_context_release(&e.expr)
	append(&node.sort_keys, keys)
}

// sort_key_of copies what a key needs to outlive the solution it came
// from: a backend's materialized term may only be valid until the next
// one, and the sort holds every row's keys at once. An expression that
// errored sorts with the unbound (see order.odin).
@(private = "file")
sort_key_of :: proc(e: ^Exec, value: Value) -> Sort_Key {
	if value.kind == .Error || value.kind == .Unbound {
		return Sort_Key{value = UNBOUND_VALUE}
	}
	term, rendered := value_to_term(value, e.allocator)
	if !rendered {
		return Sort_Key{value = UNBOUND_VALUE}
	}
	return Sort_Key{value = value_of(term), term = term}
}

@(private = "file")
order_finish :: proc(e: ^Exec, at: int) {
	node := &e.nodes[at]
	count := len(node.rows)
	if count > 1 {
		perm := make([]int, count, e.allocator)
		scratch := make([]int, count, e.allocator)
		sorted := make([][]record.Term_ID, count, e.allocator)
		defer delete(perm, e.allocator)
		defer delete(scratch, e.allocator)
		defer delete(sorted, e.allocator)
		for i in 0 ..< count {
			perm[i] = i
		}
		order_sort(perm, scratch, node.sort_keys[:], node.order.conditions[:])
		for index, i in perm {
			sorted[i] = node.rows[index]
		}
		for i in 0 ..< count {
			node.rows[i] = sorted[i]
		}
	}
	order_release_keys(e, at)
}

@(private = "file")
order_release_keys :: proc(e: ^Exec, at: int) {
	node := &e.nodes[at]
	for keys in node.sort_keys {
		for key in keys {
			if key.term != nil {
				rdf.destroy_term(key.term, e.allocator)
			}
		}
		delete(keys, e.allocator)
	}
	clear(&node.sort_keys)
}

// blocking_reset returns a Group or an Order to the state it was in
// before it collected anything, so a correlated re-run recomputes rather
// than replaying, and with them a Materialized node that collects per
// solution. An ordinary Materialized deliberately does not get it.
@(private = "file")
blocking_reset :: proc(e: ^Exec, at: int) {
	node := &e.nodes[at]
	if node.kind != .Group && node.kind != .Order && !(node.kind == .Materialized && node.recollect) {
		return
	}
	group_release(e, at)
	order_release_keys(e, at)
	for stored in node.rows {
		delete(stored, e.allocator)
	}
	clear(&node.rows)
	node.collected = false
}

// left_join_step is OPTIONAL. For each left solution the right side is
// re-run with the left's bindings already in the row — so it probes
// rather than scans — and a left solution the right cannot extend is
// emitted unextended.
//
// The hoisted conditions belong to the *match*, not to the output: a
// right solution that fails them is not a match at all, so the left
// solution still comes back alone. Putting them in a Filter above the
// join would instead drop the left solution, which is the classic way to
// get OPTIONAL wrong.
@(private = "file")
left_join_step :: proc(
	e: ^Exec,
	at: int,
	from: int,
	row: []record.Term_ID,
	have: bool,
) -> (
	out: []record.Term_ID,
	ok: bool,
	want: int,
) {
	node := &e.nodes[at]
	if from == node.input {
		if !have {
			return nil, false, -1
		}
		copy(node.saved, e.work)
		node.matched = false
		node.phase = .Pull_Right
		node_reset(e, node.right)
		return nil, false, node.right
	}
	// from the right side
	if have {
		if !conditions_hold(e, node.conditions, row) {
			return nil, false, node.right
		}
		node.matched = true
		return row, true, -1
	}
	copy(e.work, node.saved)
	node.phase = .Need_Left
	if !node.matched {
		return e.work, true, -1
	}
	return nil, false, node.input
}

// join_step is the general join: the right side re-run per left
// solution, with the left's bindings in place.
@(private = "file")
join_step :: proc(
	e: ^Exec,
	at: int,
	from: int,
	row: []record.Term_ID,
	have: bool,
) -> (
	out: []record.Term_ID,
	ok: bool,
	want: int,
) {
	node := &e.nodes[at]
	if from == node.input {
		if !have {
			return nil, false, -1
		}
		copy(node.saved, e.work)
		node.phase = .Pull_Right
		node_reset(e, node.right)
		return nil, false, node.right
	}
	if have {
		return row, true, -1
	}
	copy(e.work, node.saved)
	node.phase = .Need_Left
	return nil, false, node.input
}

// minus_excluded reports whether a solution is removed by MINUS: some
// solution of the right side is compatible with it *and* shares a
// variable. The shared-variable requirement is what makes MINUS differ
// from NOT EXISTS — with disjoint domains every solution is compatible
// with every other, and MINUS would remove everything.
//
// Compatibility is over every slot; sharing is over the query's
// variables only. The distinction is not pedantry: a MINUS inside `GRAPH
// ?g { … }` has an internal slot bound on both sides naming the graph the
// two were evaluated in, and it must go on restricting the right side to
// that graph — that is the compatibility half — without ever *being* the
// shared variable that licenses the removal. `graph-minus` pins exactly
// that: `{ ?a :p :o MINUS { ?b :p :o } }` has disjoint domains and so
// removes nothing, and the enclosing GRAPH does not change that. The
// engine's other invented slots — path endpoints, triple-term shapes,
// pattern blank nodes — are none of them in a solution's domain either,
// and are excluded here for the same reason.
@(private = "file")
minus_excluded :: proc(e: ^Exec, right: int, row: []record.Term_ID) -> bool {
	internal := e.expr.slots.internal[:]
	for stored in e.nodes[right].rows {
		shared, compatible := false, true
		for value, slot in stored {
			if value == UNBOUND || row[slot] == UNBOUND {
				continue
			}
			if value != row[slot] {
				compatible = false
				break
			}
			if !internal[slot] {
				shared = true
			}
		}
		if shared && compatible {
			return true
		}
	}
	return false
}

@(private = "file")
conditions_hold :: proc(e: ^Exec, conditions: []Expr, row: []record.Term_ID) -> bool {
	if len(conditions) == 0 {
		return true
	}
	e.expr.row = row
	expr_context_new_solution(&e.expr)
	for condition in conditions {
		value := expr_eval(&e.expr, condition)
		keep, defined := effective_boolean_value(value)
		expr_context_release(&e.expr)
		if !defined || !keep {
			return false
		}
	}
	return true
}

// bindable_id turns an expression result into something a solution row
// can hold. A value read from the store keeps its ID; a computed one is
// rendered back to a term and named with a synthetic ID (see
// expr_eval.odin). An error or an unbound result binds nothing, which is
// what §18.5's Extend asks for.
@(private = "file")
bindable_id :: proc(e: ^Exec, value: Value) -> (id: record.Term_ID, ok: bool) {
	if value.kind == .Error || value.kind == .Unbound {
		return UNBOUND, false
	}
	if value.has_source {
		return value.source, true
	}
	term, rendered := value_to_term(value, e.allocator)
	if !rendered {
		return UNBOUND, false
	}
	// A blank node the query made is by definition not one the store
	// holds (§17.4.2.2), so it must not be looked up: a label collision
	// with a node in the data would bind BNODE's result to that node.
	// Only BNODE produces a blank-node value without a source.
	if value.kind == .Blank_Node {
		return computed_id(e, term), true
	}
	// A computed term the store already holds gets the store's own ID, so
	// a later pattern can match on it — `BIND(?o+1 AS ?z) . ?s ?p ?z` is
	// a real query shape, and a synthetic ID would match nothing. Only a
	// term the data does not contain needs a name of the engine's own.
	if stored, found := exec_resolve(e.snapshot, term); found {
		rdf.destroy_term(term, e.allocator)
		return stored, true
	}
	return computed_id(e, term), true
}

// computed_id names a term the store does not hold, taking ownership of
// it. The same term always gets the same name — see Exec.computed_index
// for why that is load-bearing rather than tidy.
@(private = "file")
computed_id :: proc(e: ^Exec, term: rdf.Term) -> record.Term_ID {
	strings.builder_reset(&e.computed_key)
	term_key(&e.computed_key, term)
	if index, found := e.computed_index[strings.to_string(e.computed_key)]; found {
		rdf.destroy_term(term, e.allocator)
		return synthetic_id(index)
	}
	index := len(e.computed)
	append(&e.computed, term)
	e.computed_index[strings.clone(strings.to_string(e.computed_key), e.allocator)] = index
	return synthetic_id(index)
}

// exec_exists answers an EXISTS: does the index-th sub-plan have a
// solution, given the bindings currently in the row?
//
// The sub-plan is reset before and after. Before, because it was last
// run against a different solution; after, because whatever it bound is
// its own business — EXISTS is a test, and a variable it happened to
// bind must not leak into the answer (§17.4.1.2's substitution
// semantics, read as "the pattern is evaluated, not joined").
exec_exists :: proc(
	e: ^Exec,
	index: int,
) -> bool {
	if index < 0 || index >= len(e.exists_roots) {
		return false
	}
	root := e.exists_roots[index]
	node_reset(e, root)
	_, found := run(e, root)
	node_reset(e, root)
	return found
}

// exec_describe writes the description of each resource into a graph:
// every triple the query may read with that resource as its subject
// (see Describe_Targets for why that, and only that).
//
// It is here rather than in construct.odin because it is the one part of
// a result form that asks the store a question of its own — DESCRIBE
// answers about resources, not about solutions, so the pattern's answers
// name the subjects and the store supplies the triples.
exec_describe :: proc(
	e: ^Exec,
	targets: []record.Term_ID,
	graph: ^Result_Graph,
	q: ^Query,
) {
	for subject in targets {
		// A term the engine named itself is not in the data, and its ID is
		// in a space the store must never be shown.
		if is_synthetic(subject) {
			continue
		}
		// **The graph position is a wildcard, not a constant**
		// (SPARQL-T-0054). What a query may read is `query_init`'s
		// `scope` and `graphs`, which every read here already carries as
		// record's `Filter`; naming the default graph in the pattern
		// reached past that parameter to a constant, so a dataset
		// holding every fact in a named graph described nothing and said
		// nothing about why. Wildcard and the filter together are the
		// whole rule, and they are the same path a join reads through:
		// `.All` describes from every graph, `.Set` from the set and no
		// other. The ceiling SPARQL-T-0044 established is honoured here
		// rather than restated.
		//
		// So a triple's graph does not survive into the answer, and a
		// resource described from several graphs answers each triple
		// once — the result is a graph, and `result_graph_add` is a set.
		pattern := Match_Pattern{subject, WILDCARD, WILDCARD, WILDCARD}
		it := match_open(e, pattern)
		for {
			quad, more := match_next(e, &it)
			if !more {
				break
			}
			triple := rdf.Triple {
				subject   = query_term(q, quad[QUAD_S]),
				predicate = query_term(q, quad[QUAD_P]),
				object    = query_term(q, quad[QUAD_O]),
			}
			result_graph_add(graph, triple)
		}
	}
}

// exec_computed_term resolves a synthetic ID to the term it names. A
// consumer materializing a solution asks here before it asks the store,
// because the store has never heard of these terms.
exec_computed_term :: proc(e: ^Exec, id: record.Term_ID) -> (term: rdf.Term, ok: bool) {
	if !is_synthetic(id) {
		return nil, false
	}
	index := synthetic_index(id)
	if index < 0 || index >= len(e.computed) {
		return nil, false
	}
	return e.computed[index], true
}

// node_reset returns a subtree to its starting state so it can be run
// again — what a correlated join needs for every left solution. The
// subtree is a contiguous index range because children are built before
// their parents, so this is a loop and not a recursion.
@(private = "file")
node_reset :: proc(e: ^Exec, at: int) {
	for i in e.nodes[at].subtree_start ..= at {
		node := &e.nodes[i]
		for d in 0 ..< len(node.iter_open) {
			node.iter_open[d] = false
		}
		for d in 0 ..< len(node.bound_count) {
			for j in 0 ..< node.bound_count[d] {
				e.work[node.bound_slots[d][j]] = UNBOUND
			}
			node.bound_count[d] = 0
		}
		release_set_slots(e, node)
		blocking_reset(e, i)
		node.started = false
		node.exhausted = false
		node.produced_unit = false
		node.depth = 0
		node.phase = .Need_Left
		node.matched = false
		node.out = false
		node.row_at = 0
		node.skipped = 0
		node.emitted = 0
		node.path_at = 0
		node.start_at = 0
		node.queue_at = 0
		clear(&node.path_starts)
		clear(&node.path_result)
		clear(&node.path_queue)
		clear(&node.path_seen)
		clear(&node.path_expanded)
		clear(&node.path_nodes)
		clear(&node.graph_seen)
		clear(&node.graph_list)
		if len(node.seen) > 0 {
			// What a Distinct has seen belongs to one run of it. Only a
			// subquery evaluated per graph is ever run again, and there the
			// next graph's solutions are not duplicates of the last one's.
			for key in node.seen {
				delete(key, e.allocator)
			}
			clear(&node.seen)
		}
		// Deliberately not reset: a Materialized node's collected rows,
		// unless it collects per solution (blocking_reset). They are a
		// property of the whole sub-plan rather than of one run of it, and
		// re-running a correlated side must not forget them.
	}
}

// bgp_next advances the index-probe chain to the next solution.
//
// The state that survives between calls is the per-depth iterators and
// the bindings they produced, so resuming means asking the deepest
// iterator for its next quad — not restarting the search.
//
// **`started` is two of the three states this needs**, and the third is
// `node.exhausted`, kept by the driver rather than here (SPARQL-T-0055).
// `!started` is fresh and `started` is running; a walk that has
// backtracked to depth -1 is *finished*, and if that is not recorded the
// next call takes the `else` branch below, sets `depth = last`, finds
// the deepest iterator closed and re-opens it against whatever the
// working row still holds. `run` sets the third state where this
// procedure's `false` reaches it and `node_reset` clears it, which is
// why nothing about it appears here.
@(private = "file")
bgp_next :: proc(
	e: ^Exec,
	at: int,
) -> (
	row: []record.Term_ID,
	ok: bool,
) {
	node := &e.nodes[at]
	last := len(node.bgp.order) - 1
	if last < 0 {
		// An empty basic graph pattern is the unit table: one solution
		// binding nothing (§18.5).
		if node.started {
			return nil, false
		}
		node.started = true
		return e.work, true
	}

	if !node.started {
		node.started = true
		node.depth = 0
		if node.bgp.merge.active {
			merge_begin(e, node)
		}
	} else {
		node.depth = last
	}

	for node.depth >= 0 {
		depth := node.depth
		// Depth 1 is the merge's right side when there is one; depth 0 is
		// its left, and differs from an ordinary scan only in naming the
		// permutation that makes it ascend in the join variable.
		merged := node.bgp.merge.active && depth == 1
		if !node.iter_open[depth] {
			switch {
			case merged:
				merge_position(e, node)
			case node.bgp.merge.active && depth == 0:
				node.iters[0] = match_open_as(
					e,
					probe_pattern(e, node, 0),
					node.bgp.merge.left_order,
				)
			case:
				node.iters[depth] = match_open(e, probe_pattern(e, node, depth))
			}
			node.iter_open[depth] = true
			node.bound_count[depth] = 0
		}
		// Release what this depth bound for its previous quad before
		// asking for the next one.
		unbind_depth(e, node, depth)
		quad: Encoded_Quad
		more: bool
		if merged {
			quad, more = merge_next(e, node)
		} else {
			quad, more = match_next(e, &node.iters[depth])
		}
		if !more {
			node.iter_open[depth] = false
			node.depth -= 1
			continue
		}
		if !unify_quad(e, node, depth, quad) {
			continue
		}
		if depth == last {
			return e.work, true
		}
		node.depth += 1
	}
	return nil, false
}

// --- Merge join -----------------------------------------------------
//
// The three procedures below are the whole of it. What makes them a
// merge rather than a loop is one invariant: **both sides ascend in the
// join variable, so the right cursor never has to go back.**
//
// The left side ascends because `Plan_Merge.left_order` names a
// permutation whose key reaches the join variable immediately after the
// pattern's ground components, and those are constant across the window.
// The right side ascends for the same reason. And ascending means
// ascending *by `<` on record.Term_ID*, because record's permutations
// are radix-sorted on the raw component values — the ids are compared,
// never interpreted, which is exactly why SPARQL-T-0038's finding that
// record's id order is not SPARQL's `ORDER BY` order does not reach
// here. A merge needs a consistent total order and record has one.

// merge_begin opens the right side, once per run of the BGP.
//
// It is opened here, before depth 0 has bound anything, and that timing
// is load-bearing: `probe_pattern` substitutes whatever the working row
// holds, so at this instant it yields depth 1's pattern with the join
// variable still unbound — the static window the merge is priced on. A
// binding an enclosing operator supplied is substituted and welcome; it
// narrows the window without disturbing its order.
//
// **This is why node_reset says nothing about the merge.** A run begins
// only from `!started`, and node_reset's whole effect on a BGP is to
// clear that flag and the `exhausted` one beside it, so every re-run —
// including a correlated one under a different outer binding — arrives
// here and re-opens against the bindings of that moment. There is no
// per-run merge state that outlives this procedure.
@(private = "file")
merge_begin :: proc(e: ^Exec, node: ^Exec_Node) {
	node.merge_main.scan = match_open_as(
		e,
		probe_pattern(e, node, 1),
		node.bgp.merge.right_order,
	)
	merge_advance(e, &node.merge_main)
	node.merge_have = false
}

// merge_position places the replay cursor for the join value depth 0 has
// just bound. This is what runs where the nested loop would open a probe.
@(private = "file")
merge_position :: proc(e: ^Exec, node: ^Exec_Node) {
	merge := node.bgp.merge
	want := e.work[merge.slot]
	if !node.merge_have || node.merge_value != want {
		// A join value depth 0 has not produced before. Depth 0 ascends,
		// so a value the main cursor has already passed can never be
		// asked for again — which is what makes this a forward walk over
		// the window rather than a seek into it.
		for node.merge_main.valid && node.merge_main.quad[merge.right_pos] < want {
			merge_advance(e, &node.merge_main)
		}
		node.merge_value = want
		node.merge_have = true
		node.merge_group = node.merge_main
	}
	node.merge_cur = node.merge_group
}

// merge_next yields the next fact of the current join value's run, and
// reports the run's end the way an exhausted scan does, so the depth
// loop above backtracks without knowing which it was talking to.
@(private = "file")
merge_next :: proc(e: ^Exec, node: ^Exec_Node) -> (quad: Encoded_Quad, ok: bool) {
	merge := node.bgp.merge
	if !node.merge_cur.valid || node.merge_cur.quad[merge.right_pos] != node.merge_value {
		// Spent. The replay cursor is now on the first fact past the run,
		// which is where the search for the next join value would start
		// — so hand that position to the main cursor instead of walking
		// the run again. Idempotent: every row of a repeated left value
		// stops in the same place.
		node.merge_main = node.merge_cur
		return {}, false
	}
	quad = node.merge_cur.quad
	merge_advance(e, &node.merge_cur)
	return quad, true
}

@(private = "file")
merge_advance :: proc(e: ^Exec, c: ^Merge_Cursor) {
	c.quad, c.valid = match_next(e, &c.scan)
}

// --- Property paths -------------------------------------------------

// nps_next yields the next match of a negated property set: any triple in
// the active graph whose predicate is not one of the excluded IDs, read
// forwards or backwards.
//
// It is a basic graph pattern with the predicate left open and a rejection
// test on the way out, so it borrows the depth-0 iterator slot and the
// bound-slot bookkeeping and lets node_reset clean up after it.
@(private = "file")
nps_next :: proc(
	e: ^Exec,
	at: int,
) -> (
	row: []record.Term_ID,
	ok: bool,
) {
	node := &e.nodes[at]
	plan := node.nps
	subject_position := QUAD_O if plan.inverse else QUAD_S
	object_position := QUAD_S if plan.inverse else QUAD_O

	if !node.iter_open[0] {
		pattern: Match_Pattern
		pattern[QUAD_P] = WILDCARD
		pattern[subject_position] = probe_id(e, plan.subject)
		pattern[object_position] = probe_id(e, plan.object)
		pattern[QUAD_G] = probe_id(e, plan.graph)
		// The second copy of the assert probe_pattern used to carry, and
		// gone for the same reason: on record UNBOUND and WILDCARD are
		// one value, so this asserted 0 != 0 and fired on any negated
		// property set with an unbound endpoint. See probe_pattern.
		node.iters[0] = match_open(e, pattern)
		node.iter_open[0] = true
		node.bound_count[0] = 0
	}

	for {
		unbind_depth(e, node, 0)
		quad, more := match_next(e, &node.iters[0])
		if !more {
			node.iter_open[0] = false
			return nil, false
		}
		if id_excluded(plan.excluded[:], quad[QUAD_P]) {
			continue
		}
		if !nps_unify(e, node, quad, subject_position, object_position) {
			continue
		}
		return e.work, true
	}
}

@(private = "file")
id_excluded :: proc(excluded: []record.Term_ID, id: record.Term_ID) -> bool {
	for candidate in excluded {
		if candidate == id {
			return true
		}
	}
	return false
}

// probe_id is a plan reference as a match-pattern position: a ground ID,
// the value a bound slot holds, or a wildcard.
@(private = "file")
probe_id :: proc(e: ^Exec, ref: Plan_Ref) -> record.Term_ID {
	if !plan_ref_is_var(ref) {
		return ref.id
	}
	// An unbound slot is a wildcard, and on record that substitution is
	// the identity: both are 0. Written out rather than returned bare
	// because the two meanings are still two — see ids.odin.
	value := e.work[ref.slot]
	return WILDCARD if value == UNBOUND else value
}

@(private = "file")
nps_unify :: proc(
	e: ^Exec,
	node: ^Exec_Node,
	quad: Encoded_Quad,
	subject_position, object_position: int,
) -> bool {
	plan := node.nps
	count := 0
	pairs := [3][2]int {
		{subject_position, 0},
		{object_position, 1},
		{QUAD_G, 2},
	}
	refs := [3]Plan_Ref{plan.subject, plan.object, plan.graph}
	for pair in pairs {
		ref := refs[pair[1]]
		if !plan_ref_is_var(ref) {
			continue
		}
		value := quad[pair[0]]
		current := e.work[ref.slot]
		// GRAPH ?g ranges over the named graphs alone: the same exclusion
		// unify_quad makes, for the same reason.
		unnamed := pair[0] == QUAD_G && value == STORED_DEFAULT_GRAPH
		if unnamed || current != UNBOUND {
			if unnamed || current != value {
				for i in 0 ..< count {
					e.work[node.bound_slots[0][i]] = UNBOUND
				}
				node.bound_count[0] = 0
				return false
			}
			continue
		}
		e.work[ref.slot] = value
		node.bound_slots[0][count] = ref.slot
		count += 1
	}
	node.bound_count[0] = count
	return true
}

// path_next hands out the solutions of one repeat form (§18.4's `?`, `*`,
// and `+`), a start node at a time.
//
// Each start gets its reachable set computed in full — the set is what
// makes the three forms sets rather than bags, and it is per start, so two
// starts reaching the same node are two solutions — and the set is then
// handed out one solution per call.
@(private = "file")
path_next :: proc(
	e: ^Exec,
	at: int,
) -> (
	row: []record.Term_ID,
	ok: bool,
) {
	node := &e.nodes[at]
	if !node.started {
		node.started = true
		path_setup(e, at)
	}
	for {
		release_set_slots(e, node)
		if node.path_at >= len(node.path_result) {
			if node.start_at >= len(node.path_starts) {
				return nil, false
			}
			node.path_start = node.path_starts[node.start_at]
			node.start_at += 1
			path_closure(e, at)
			node.path_at = 0
			continue
		}
		reached := node.path_result[node.path_at]
		node.path_at += 1
		if path_emit(e, at, node.path_start, reached) {
			return e.work, true
		}
	}
}

// path_setup picks which of §18.4's cases this pattern is, and what the
// traversal starts from.
//
// The case comes from the *pattern*: a ground endpoint fixes an end
// whatever the row says, and two variable endpoints mean the zero-length
// pairs are restricted to nodes(G) even when an enclosing solution has
// already bound one of them. A binding is then only a filter, which is
// what makes the operator safe to evaluate correlated — and it is why
// `VALUES ?v { 1 } . ?v :p? ?v` over a graph without 1 answers nothing.
@(private = "file")
path_setup :: proc(
	e: ^Exec,
	at: int,
) {
	node := &e.nodes[at]
	plan := node.path
	clear(&node.path_starts)
	clear(&node.path_result)
	node.path_at = 0
	node.start_at = 0
	node.backward = false
	node.check_nodes = plan.subject.slot >= 0 && plan.object.slot >= 0

	if value, fixed := path_end_value(e, plan.subject); fixed {
		append(&node.path_starts, value)
		return
	}
	if value, fixed := path_end_value(e, plan.object); fixed {
		// Nothing fixes the subject, so the traversal runs the step from
		// its object end instead of enumerating a graph to find the
		// subjects that reach this one.
		node.backward = true
		append(&node.path_starts, value)
		return
	}
	// Both ends are unbound variables: §18.4 ranges over the active
	// graph's nodes. Every start is then in nodes(G) by construction, so
	// the zero-length restriction needs no test of its own.
	node.check_nodes = false
	path_collect_nodes(e, at)
}

// path_end_value is the term an endpoint is pinned to, if any: a ground
// term, or whatever an enclosing solution has already bound the variable
// to.
@(private = "file")
path_end_value :: proc(e: ^Exec, end: Plan_Path_End) -> (id: record.Term_ID, fixed: bool) {
	if end.slot < 0 {
		return end.id, true
	}
	value := e.work[end.slot]
	if value == UNBOUND {
		return UNBOUND, false
	}
	return value, true
}

// path_collect_nodes fills the start list with nodes(G): every subject and
// every object of the active graph, each once. Objects included — a
// literal is a node of the graph, and `?X foaf:knows* ?Y` over data with a
// literal object has to answer for it.
//
// It reads every quad of the graph to do it, which is the same gap
// Plan_Graph_Scan runs into from the other side: the match interface can
// stream quads but cannot be asked for the terms it holds. Recorded as
// store evidence for SPARQL-T-0019.
@(private = "file")
path_collect_nodes :: proc(
	e: ^Exec,
	at: int,
) {
	node := &e.nodes[at]
	clear(&node.path_nodes)
	pattern := Match_Pattern {
		WILDCARD,
		WILDCARD,
		WILDCARD,
		path_graph_id(e, node.path.graph),
	}
	it := match_open(e, pattern)
	for {
		quad, more := match_next(e, &it)
		if !more {
			return
		}
		for position in ([2]int{QUAD_S, QUAD_O}) {
			id := quad[position]
			if id in node.path_nodes {
				continue
			}
			node.path_nodes[id] = true
			append(&node.path_starts, id)
		}
	}
}

// path_in_nodes reports whether a term is a node of the active graph.
@(private = "file")
path_in_nodes :: proc(
	e: ^Exec,
	at: int,
	id: record.Term_ID,
) -> bool {
	// A term the engine named itself is by construction not in the data,
	// and its ID is in a space the store must never be shown.
	if is_synthetic(id) {
		return false
	}
	graph := path_graph_id(e, e.nodes[at].path.graph)
	for position in ([2]int{QUAD_S, QUAD_O}) {
		pattern := Match_Pattern{WILDCARD, WILDCARD, WILDCARD, graph}
		pattern[position] = id
		it := match_open(e, pattern)
		_, found := match_next(e, &it)
		if found {
			return true
		}
	}
	return false
}

// path_graph_id is the graph a path evaluates in. A variable here is
// always bound by the time a path runs: plan building puts a graph scan
// directly in front of every path pattern under GRAPH ?g, as the left
// side of a join whose right side is the path (the Alg_Path case of
// plan_build), so whatever the body around it is and however it is run —
// inline, collected before the query, inside an EXISTS — the scan has
// bound the slot before the path is started. It used to sit above the
// clause's body instead, which a body collected on its own did not see
// (graph_path_test.odin).
@(private = "file")
path_graph_id :: proc(e: ^Exec, ref: Plan_Ref) -> record.Term_ID {
	if !plan_ref_is_var(ref) {
		return ref.id
	}
	value := e.work[ref.slot]
	// Still exact on record, where UNBOUND is 0 and so is a fact's
	// default graph: a graph *variable* is bound by graph_scan_next,
	// which skips the default graph precisely because it has no name to
	// bind. So 0 here means unbound and nothing else.
	assert(value != UNBOUND, "a property path ran with its graph variable unbound")
	return value
}

// path_closure fills the result list with the nodes the current start
// reaches, breadth first.
//
// The frontier is an explicit queue and the expanded set is what makes a
// cycle terminate: a node is expanded at most once, so the walk is bounded
// by the graph and a chain of any depth costs stack depth of zero.
@(private = "file")
path_closure :: proc(
	e: ^Exec,
	at: int,
) {
	node := &e.nodes[at]
	plan := node.path
	clear(&node.path_result)
	clear(&node.path_seen)
	clear(&node.path_expanded)
	clear(&node.path_queue)
	node.queue_at = 0
	start := node.path_start

	if plan.include_start {
		if !node.check_nodes || path_in_nodes(e, at, start) {
			node.path_seen[start] = true
			append(&node.path_result, start)
		}
	}
	// `+` does not put the start in the result, but it does expand it: a
	// start that a cycle leads back to *is* reached in one or more steps,
	// and arrives through the frontier like any other node.
	append(&node.path_queue, start)
	node.path_expanded[start] = true

	for node.queue_at < len(node.path_queue) {
		from := node.path_queue[node.queue_at]
		node.queue_at += 1
		// A term the store does not hold has no edges, and asking would
		// mean handing the store an ID it never issued.
		if is_synthetic(from) {
			continue
		}
		clear(&node.path_step_out)
		exec_path_expand(e, at, from, node.backward, &node.path_step_out)
		for reached in node.path_step_out {
			if !(reached in node.path_seen) {
				node.path_seen[reached] = true
				append(&node.path_result, reached)
			}
			if plan.closure && !(reached in node.path_expanded) {
				node.path_expanded[reached] = true
				append(&node.path_queue, reached)
			}
		}
	}
}

// path_emit binds one (start, reached) pair into the solution row, or
// reports that the row already says otherwise.
@(private = "file")
path_emit :: proc(e: ^Exec, at: int, start, reached: record.Term_ID) -> bool {
	node := &e.nodes[at]
	plan := node.path
	subject_value := reached if node.backward else start
	object_value := start if node.backward else reached
	// Subject first: a pattern whose two ends are the same variable —
	// `?v :p* ?v` — is answered by the object test seeing what the subject
	// just bound.
	if !path_bind(e, node, plan.subject, subject_value) {
		release_set_slots(e, node)
		return false
	}
	if !path_bind(e, node, plan.object, object_value) {
		release_set_slots(e, node)
		return false
	}
	return true
}

@(private = "file")
path_bind :: proc(
	e: ^Exec,
	node: ^Exec_Node,
	end: Plan_Path_End,
	value: record.Term_ID,
) -> bool {
	if end.slot < 0 {
		return end.id == value
	}
	current := e.work[end.slot]
	if current != UNBOUND {
		return current == value
	}
	e.work[end.slot] = value
	append(&node.set_slots, end.slot)
	return true
}

// exec_path_expand runs a property path's step sub-plan from one node and
// collects everything it reaches in one step.
//
// The step is an ordinary operator tree over two internal slots — bind the
// one end, read the other — which is what lets a step be any path at all:
// a sequence, an alternative, a negated set, or another repeat. It is
// reset before and after, and the two slots are restored, so a traversal
// leaves nothing of itself in the row.
exec_path_expand :: proc(
	e: ^Exec,
	at: int,
	from: record.Term_ID,
	backward: bool,
	out: ^[dynamic]record.Term_ID,
) {
	plan := e.nodes[at].path
	step := e.nodes[at].input
	entry := plan.out_slot if backward else plan.in_slot
	exit := plan.in_slot if backward else plan.out_slot

	saved_entry := e.work[entry]
	saved_exit := e.work[exit]
	node_reset(e, step)
	e.work[entry] = from
	e.work[exit] = UNBOUND
	for {
		_, more := run(e, step)
		if !more {
			break
		}
		reached := e.work[exit]
		if reached != UNBOUND {
			append(out, reached)
		}
	}
	node_reset(e, step)
	e.work[entry] = saved_entry
	e.work[exit] = saved_exit
}

// probe_pattern substitutes the row's current bindings into the pattern
// at a depth. An unbound variable becomes a wildcard; a bound one
// narrows the match to exactly its value, which is what makes this an
// index probe rather than a scan and a filter.
@(private = "file")
probe_pattern :: proc(e: ^Exec, node: ^Exec_Node, depth: int) -> Match_Pattern {
	triple := node.bgp.triples[node.bgp.order[depth]]
	pattern: Match_Pattern
	for position, i in triple {
		if !plan_ref_is_var(position) {
			pattern[i] = position.id
			continue
		}
		value := e.work[position.slot]
		pattern[i] = WILDCARD if value == UNBOUND else value
	}
	// **The assert that stood here is gone, not moved** (SPARQL-T-0031).
	// It read "UNBOUND leaked into a match pattern", and against
	// odin-rdf-store it was a real check: UNBOUND was its own sentinel,
	// distinct from WILDCARD, and one reaching a pattern would silently
	// widen a probe into a full scan. On record the two are the same
	// value by design — an unbound position *is* the wildcard — so the
	// same text would assert that 0 != 0 and fail every probe over an
	// unbound variable. There is nothing left to check here: the
	// substitution above is total, and a synthetic id (the one value that
	// must never reach the store) is caught where it is made rather than
	// where it is used.
	return pattern
}

// unify_quad binds a matched quad's terms into the row, and reports
// whether it is consistent with what the row already holds. A variable
// repeated within one pattern (`?a ?a ?b`) is checked here: the store
// matched a wildcard in both positions, and the second occurrence sees
// the value the first bound.
@(private = "file")
unify_quad :: proc(e: ^Exec, node: ^Exec_Node, depth: int, quad: Encoded_Quad) -> bool {
	pattern := node.bgp.order[depth]
	triple := node.bgp.triples[pattern]
	count := 0
	for position, i in triple {
		if !plan_ref_is_var(position) {
			continue
		}
		if i == QUAD_G && quad[i] == STORED_DEFAULT_GRAPH {
			// A variable in the graph position comes only from GRAPH ?g,
			// which ranges over the *named* graphs — the default graph is
			// not one of them and has no name to bind. record's pattern
			// cannot say "any named graph" either (an unbound G spans
			// both, and Filter.graphs takes a set of names rather than a
			// class), so the exclusion happens here, over-fetching and
			// filtering. That is the same gap SPARQL-T-0019 recorded
			// against odin-rdf-store, carried across the port unchanged.
			//
			// The test is on the *stored* default graph — 0 — and not on
			// DEFAULT_GRAPH, which is a pattern value record's facts never
			// carry.
			for j in 0 ..< count {
				e.work[node.bound_slots[depth][j]] = UNBOUND
			}
			node.bound_count[depth] = 0
			return false
		}
		current := e.work[position.slot]
		if current != UNBOUND {
			if current != quad[i] {
				for j in 0 ..< count {
					e.work[node.bound_slots[depth][j]] = UNBOUND
				}
				node.bound_count[depth] = 0
				return false
			}
			continue
		}
		e.work[position.slot] = quad[i]
		node.bound_slots[depth][count] = position.slot
		count += 1
	}
	node.bound_count[depth] = count
	if len(node.bgp.shapes) == 0 {
		return true
	}
	// The triple terms this pattern wrote out. A shape's own slot was
	// bound above (or by an earlier shape, for a nested one), so one
	// forward pass suffices: the list is in pre-order.
	range := node.bgp.shape_range[pattern]
	for at in range[0] ..< range[1] {
		if unify_shape(e, node, depth, at) {
			continue
		}
		unbind_depth(e, node, depth)
		return false
	}
	return true
}

// unify_shape checks one matched triple term against the components the
// pattern wrote, binding the variables among them. It is the same
// bind-or-compare unification unify_quad does for a quad's positions,
// over a term the store handed back whole.
@(private = "file")
unify_shape :: proc(e: ^Exec, node: ^Exec_Node, depth: int, at: int) -> bool {
	shape := node.bgp.shapes[at]
	id := e.work[shape.slot]
	// An unbound slot names no term, and record's snapshot_kind asserts
	// on an id that is not one of the snapshot's rather than answering.
	if id == UNBOUND {
		return false
	}
	if record.snapshot_kind(e.snapshot, id) != .Triple {
		// The position matched something that is not a triple term at
		// all — an IRI, a literal. Not an error: the pattern simply does
		// not hold here.
		return false
	}
	parts, read := exec_triple_parts(e.snapshot, id)
	if !read {
		return false
	}
	for part, i in shape.parts {
		if !plan_ref_is_var(part) {
			if part.id != parts[i] {
				return false
			}
			continue
		}
		current := e.work[part.slot]
		if current != UNBOUND {
			if current != parts[i] {
				return false
			}
			continue
		}
		e.work[part.slot] = parts[i]
		node.bound_slots[depth][node.bound_count[depth]] = part.slot
		node.bound_count[depth] += 1
	}
	return true
}

@(private = "file")
unbind_depth :: proc(e: ^Exec, node: ^Exec_Node, depth: int) {
	for i in 0 ..< node.bound_count[depth] {
		e.work[node.bound_slots[depth][i]] = UNBOUND
	}
	node.bound_count[depth] = 0
}

// row_key is a solution's identity for DISTINCT: the raw bytes of the term
// IDs it is compared by (compare_slots). Deduplication is the one place the
// streaming path has to retain something, so it is the one place it
// allocates — and the key is the row's bytes rather than a rendering of its
// terms, because that is what evaluating over IDs buys.
@(private)
row_key :: proc(row: []record.Term_ID, allocator: runtime.Allocator) -> string {
	bytes := transmute([]u8)runtime.Raw_Slice{data = raw_data(row), len = len(row) * size_of(record.Term_ID)}
	return strings.clone(string(bytes), allocator)
}
