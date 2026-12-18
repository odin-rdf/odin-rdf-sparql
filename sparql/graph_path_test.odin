// Property paths under `GRAPH ?g`, wherever the path sits in the body.
//
// A path *reads* its active graph — the traversal's steps and §18.4's
// nodes(G) both have to know which graph they are in before they start —
// where a triple pattern binds it by matching. So whatever binds a GRAPH
// variable has to have run before any path inside the clause does, and
// that has to hold for every way the body can be planned, not only the
// one where the path is the body: beside an OPTIONAL, which makes the
// body something that is collected rather than probed; on the right of a
// MINUS; inside a subquery or an EXISTS. Each of those used to run the
// path with the graph unbound. Where both of its ends were variables that
// was an assertion, which aborts the process that ran a query its user
// wrote; where one end was fixed it was a wrong answer, the path's steps
// matching in every graph at once.
//
// Every case here is valid SPARQL 1.1, run through the public query
// interface, and asserted against what §18.5 and §18.4 give for it.
package sparql

import "core:slice"
import "core:strings"
import "core:testing"

import rdf "rdf:rdf"
import record "record:record"

// A small tree in one named graph, and a second graph holding an edge that
// would join the tree up if a path were ever to cross from one graph into
// the other.
@(private = "file")
TREE :: `@prefix : <http://example/> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
:a :parent :root .
:b :parent :a .
:root rdfs:label "root" .
:a rdfs:label "a" .
:b rdfs:label "b" .
`

@(private = "file")
OTHER :: `@prefix : <http://example/> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
:c :parent :b .
:c rdfs:label "c" .
`

@(private = "file")
PREFIXES :: `PREFIX : <http://example/>
PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#>
`

// The query this file was written for, as it was seen in practice with
// its IRIs made generic: a zero-or-more path inside GRAPH ?g, an OPTIONAL
// beside it, and a FILTER and a VALUES outside. It is run over both
// graphs, so a path that crossed from one into the other would show.
@(test)
test_graph_path_beside_optional_full :: proc(t: ^testing.T) {
	rows, ok := tree_solve(
		t,
		PREFIXES +
		`SELECT ?node ?label ?up ?upLabel WHERE {
		  GRAPH ?g {
		    ?node :parent* ?top .
		    ?node rdfs:label ?label .
		    OPTIONAL { ?node :parent ?up . ?up rdfs:label ?upLabel }
		  }
		  FILTER(?node != :root)
		  VALUES ?top { :root }
		}`,
	)
	defer destroy_rows(&rows)
	if !ok {
		return
	}
	expect_sorted(
		t,
		&rows,
		{
			`?label="a" ?node=<http://example/a> ?up=<http://example/root> ?upLabel="root"`,
			`?label="b" ?node=<http://example/b> ?up=<http://example/a> ?upLabel="a"`,
		},
	)
}

// The smallest query that reached the assertion: a path whose two ends are
// both variables, so that §18.4's zero-length case has to enumerate
// nodes(G), and an OPTIONAL beside it in the same GRAPH ?g body. No
// VALUES, no FILTER, and each of the three repeat operators does it.
@(test)
test_graph_path_beside_optional_reduced :: proc(t: ^testing.T) {
	Case :: struct {
		op:   string,
		want: []string,
	}
	ZERO :: [?]string {
		`?g=<http://example/g1> ?o=<http://example/a> ?s=<http://example/a> ?x=<http://example/root>`,
		`?g=<http://example/g1> ?o=<http://example/b> ?s=<http://example/b> ?x=<http://example/a>`,
		`?g=<http://example/g1> ?o=<http://example/root> ?s=<http://example/root>`,
		`?g=<http://example/g1> ?o="a" ?s="a"`,
		`?g=<http://example/g1> ?o="b" ?s="b"`,
		`?g=<http://example/g1> ?o="root" ?s="root"`,
	}
	ONE :: [?]string {
		`?g=<http://example/g1> ?o=<http://example/a> ?s=<http://example/b> ?x=<http://example/a>`,
		`?g=<http://example/g1> ?o=<http://example/root> ?s=<http://example/a> ?x=<http://example/root>`,
	}
	TWO :: `?g=<http://example/g1> ?o=<http://example/root> ?s=<http://example/b> ?x=<http://example/a>`
	cases := [?]Case {
		{"*", {ZERO[0], ZERO[1], ZERO[2], ZERO[3], ZERO[4], ZERO[5], ONE[0], ONE[1], TWO}},
		{"+", {ONE[0], ONE[1], TWO}},
		{"?", {ZERO[0], ZERO[1], ZERO[2], ZERO[3], ZERO[4], ZERO[5], ONE[0], ONE[1]}},
	}
	for c in cases {
		query := strings.concatenate(
			{PREFIXES, `SELECT * WHERE { GRAPH ?g { ?s :parent`, c.op, ` ?o OPTIONAL { ?s :parent ?x } } }`},
		)
		defer delete(query)
		rows, ok := tree_solve(t, query, one_graph = true)
		defer destroy_rows(&rows)
		if !ok {
			return
		}
		expect_sorted(t, &rows, c.want)
	}
}

// The data never mattered: the body beside the OPTIONAL was collected
// before the query ran, so an empty store aborted the same way. It has
// no named graph, so the clause has nothing to range over.
@(test)
test_graph_path_over_an_empty_store :: proc(t: ^testing.T) {
	d: Test_DB
	defer test_db_close(&d)
	if !test_db_open(t, &d, "graph-path-empty") {
		return
	}
	rows, ok := test_solve(
		t,
		&d,
		PREFIXES + `SELECT * WHERE { GRAPH ?g { ?s :parent* ?o OPTIONAL { ?s :parent ?x } } }`,
		render_graph_path,
	)
	defer destroy_rows(&rows)
	if !ok {
		return
	}
	expect_rows(t, rows, {})
}

// Every other place a path can sit in a GRAPH ?g body, each over both
// graphs. Those that did not abort answered wrongly instead: a body run
// with its graph unbound let the path's steps match in any graph, so
// :c, whose parent :b is in the other graph, was found to reach :root.
@(test)
test_graph_path_placements :: proc(t: ^testing.T) {
	Case :: struct {
		about: string,
		query: string,
		want:  []string,
	}
	cases := [?]Case {
		{
			"a ground end beside an OPTIONAL stays in its graph",
			`SELECT ?g ?s ?l WHERE { GRAPH ?g { ?s :parent+ :root OPTIONAL { ?s rdfs:label ?l } } }`,
			{
				`?g=<http://example/g1> ?l="a" ?s=<http://example/a>`,
				`?g=<http://example/g1> ?l="b" ?s=<http://example/b>`,
			},
		},
		{
			"on the right of a MINUS, with a ground end",
			`SELECT ?g ?s WHERE { GRAPH ?g { ?s rdfs:label ?l MINUS { ?s :parent+ :root } } }`,
			{`?g=<http://example/g1> ?s=<http://example/root>`, `?g=<http://example/g2> ?s=<http://example/c>`},
		},
		{
			"on the right of a MINUS, both ends variables",
			`SELECT ?g ?s WHERE { GRAPH ?g { ?s rdfs:label ?l MINUS { ?s :parent+ ?o . ?o rdfs:label "root" } } }`,
			{`?g=<http://example/g1> ?s=<http://example/root>`, `?g=<http://example/g2> ?s=<http://example/c>`},
		},
		{
			"inside a subquery",
			`SELECT ?g ?s ?o WHERE { GRAPH ?g { { SELECT ?s ?o WHERE { ?s :parent+ ?o } } } }`,
			{
				`?g=<http://example/g1> ?o=<http://example/a> ?s=<http://example/b>`,
				`?g=<http://example/g1> ?o=<http://example/root> ?s=<http://example/a>`,
				`?g=<http://example/g1> ?o=<http://example/root> ?s=<http://example/b>`,
				`?g=<http://example/g2> ?o=<http://example/b> ?s=<http://example/c>`,
			},
		},
		{
			"inside an EXISTS whose pattern is collected",
			`SELECT ?g ?s WHERE { GRAPH ?g { ?s rdfs:label ?l FILTER EXISTS { ?s :parent+ ?o OPTIONAL { ?o rdfs:label ?ol } } } }`,
			{
				`?g=<http://example/g1> ?s=<http://example/a>`,
				`?g=<http://example/g1> ?s=<http://example/b>`,
				`?g=<http://example/g2> ?s=<http://example/c>`,
			},
		},
		{
			"inside an OPTIONAL",
			`SELECT ?g ?s ?o WHERE { GRAPH ?g { ?s rdfs:label ?l OPTIONAL { ?s :parent+ ?o } } }`,
			{
				`?g=<http://example/g1> ?o=<http://example/a> ?s=<http://example/b>`,
				`?g=<http://example/g1> ?o=<http://example/root> ?s=<http://example/a>`,
				`?g=<http://example/g1> ?o=<http://example/root> ?s=<http://example/b>`,
				`?g=<http://example/g1> ?s=<http://example/root>`,
				`?g=<http://example/g2> ?o=<http://example/b> ?s=<http://example/c>`,
			},
		},
		{
			// nodes(g1) is six terms and g1 has three non-zero pairs;
			// nodes(g2) is three and g2 has one.
			"beside a BIND, counted per graph",
			`SELECT ?g (COUNT(*) AS ?n) WHERE { GRAPH ?g { ?s :parent* ?o BIND(1 AS ?one) } } GROUP BY ?g`,
			{`?g=<http://example/g1> ?n="9"`, `?g=<http://example/g2> ?n="4"`},
		},
		{
			"a repeat nested inside a repeat's step",
			`SELECT ?g ?s WHERE { GRAPH ?g { ?s (:parent/:parent?)+ :root OPTIONAL { ?s rdfs:label ?l } } }`,
			{`?g=<http://example/g1> ?s=<http://example/a>`, `?g=<http://example/g1> ?s=<http://example/b>`},
		},
		{
			"a negated property set beside an OPTIONAL",
			`SELECT ?g ?s ?o WHERE { GRAPH ?g { ?s !rdfs:label ?o OPTIONAL { ?o rdfs:label ?l } } }`,
			{
				`?g=<http://example/g1> ?o=<http://example/a> ?s=<http://example/b>`,
				`?g=<http://example/g1> ?o=<http://example/root> ?s=<http://example/a>`,
				`?g=<http://example/g2> ?o=<http://example/b> ?s=<http://example/c>`,
			},
		},
		{
			"after a VALUES and before a FILTER outside the clause",
			`SELECT ?g ?s WHERE { VALUES ?top { :root } GRAPH ?g { ?s :parent* ?top OPTIONAL { ?s rdfs:label ?l } } FILTER(?s != ?top) }`,
			{`?g=<http://example/g1> ?s=<http://example/a>`, `?g=<http://example/g1> ?s=<http://example/b>`},
		},
		{
			// :root is a term of the store and not a graph, so GRAPH ?g
			// with ?g bound to it has nothing to range over — even for a
			// path whose zero-length case needs no data.
			"?g bound outside to a term that names no graph",
			`SELECT ?g ?s WHERE { VALUES ?g { :g1 :root } GRAPH ?g { :a :parent* ?s } }`,
			{`?g=<http://example/g1> ?s=<http://example/a>`, `?g=<http://example/g1> ?s=<http://example/root>`},
		},
	}
	for c in cases {
		query := strings.concatenate({PREFIXES, c.query})
		defer delete(query)
		rows, ok := tree_solve(t, query)
		defer destroy_rows(&rows)
		if !testing.expectf(t, ok, "%s: did not run", c.about) {
			continue
		}
		slice.sort(rows[:])
		want := slice.clone(c.want, context.temp_allocator)
		slice.sort(want)
		testing.expectf(t, slice.equal(rows[:], want), "%s:\n got  %v\n want %v", c.about, rows, want)
	}
}

// A subquery under GRAPH ?g reports the graph its solutions were found in.
// Its projection masks everything it does not name, the engine's graph
// slot with the rest, so it used to come back with ?g unbound whether or
// not it held a path.
@(test)
test_graph_subquery_binds_the_graph :: proc(t: ^testing.T) {
	rows, ok := tree_solve(
		t,
		PREFIXES + `SELECT ?g ?s WHERE { GRAPH ?g { { SELECT ?s WHERE { ?s rdfs:label ?l } } } }`,
	)
	defer destroy_rows(&rows)
	if !ok {
		return
	}
	expect_sorted(
		t,
		&rows,
		{
			`?g=<http://example/g1> ?s=<http://example/a>`,
			`?g=<http://example/g1> ?s=<http://example/b>`,
			`?g=<http://example/g1> ?s=<http://example/root>`,
			`?g=<http://example/g2> ?s=<http://example/c>`,
		},
	)
}

// The graph a path's scan checks for is checked against the graphs the
// query may read: a graph outside the application's set does not exist
// for it, so a zero-length path, which needs no data, still answers
// nothing there.
@(test)
test_graph_path_respects_the_graph_set :: proc(t: ^testing.T) {
	d: Test_DB
	defer test_db_close(&d)
	if !test_db_open(t, &d, "graph-path-set") {
		return
	}
	if !test_db_load(t, &d, TREE, rdf.IRI("http://example/g1")) ||
	   !test_db_load(t, &d, OTHER, rdf.IRI("http://example/g2")) {
		return
	}
	snap, pinned := test_db_snap(t, &d)
	if !pinned {
		return
	}
	g2, found := record.snapshot_resolve(snap, rdf.IRI("http://example/g2"))
	if !testing.expect(t, found, "g2 is not in the store") {
		return
	}
	rows, ok := test_solve(
		t,
		&d,
		PREFIXES + `SELECT ?g ?s WHERE { VALUES ?g { :g1 :g2 } GRAPH ?g { :a :parent* ?s } }`,
		render_graph_path,
		scope = .Set,
		graphs = {g2},
	)
	defer destroy_rows(&rows)
	if !ok {
		return
	}
	expect_sorted(t, &rows, {`?g=<http://example/g2> ?s=<http://example/a>`})
}

// --- helpers --------------------------------------------------------

// tree_solve loads TREE into <g1> and, unless one_graph, OTHER into <g2>,
// and runs the query.
@(private = "file")
tree_solve :: proc(
	t: ^testing.T,
	query: string,
	one_graph := false,
	loc := #caller_location,
) -> (
	rows: [dynamic]string,
	ok: bool,
) {
	d: Test_DB
	defer test_db_close(&d)
	if !test_db_open(t, &d, "graph-path", loc = loc) {
		return nil, false
	}
	if !test_db_load(t, &d, TREE, rdf.IRI("http://example/g1"), loc = loc) {
		return nil, false
	}
	if !one_graph && !test_db_load(t, &d, OTHER, rdf.IRI("http://example/g2"), loc = loc) {
		return nil, false
	}
	return test_solve(t, &d, query, render_graph_path, loc)
}

// expect_sorted compares as multisets: the order a GRAPH ?g body yields
// its solutions in is the order graphs and nodes are met, which nothing
// in the specification fixes.
@(private = "file")
expect_sorted :: proc(t: ^testing.T, rows: ^[dynamic]string, want: []string, loc := #caller_location) {
	slice.sort(rows[:])
	sorted := slice.clone(want, context.temp_allocator)
	slice.sort(sorted)
	expect_rows(t, rows^, sorted, loc)
}

// render_graph_path writes a solution's bindings in variable-name order,
// IRIs in angle brackets and literals by their lexical form alone.
@(private = "file")
render_graph_path :: proc(q: ^Query, row: []record.Term_ID, names: []string, internal: []bool) -> string {
	order := make([dynamic]int, context.temp_allocator)
	for id, slot in row {
		if id == UNBOUND || internal[slot] {
			continue
		}
		at := len(order)
		for at > 0 && names[order[at - 1]] > names[slot] {
			at -= 1
		}
		inject_at(&order, at, slot)
	}
	b := strings.builder_make()
	for slot, i in order {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_byte(&b, '?')
		strings.write_string(&b, names[slot])
		strings.write_byte(&b, '=')
		#partial switch v in query_term(q, row[slot]) {
		case rdf.IRI:
			strings.write_byte(&b, '<')
			strings.write_string(&b, string(v))
			strings.write_byte(&b, '>')
		case rdf.Literal:
			strings.write_byte(&b, '"')
			strings.write_string(&b, v.lexical)
			strings.write_byte(&b, '"')
		case:
			strings.write_string(&b, "_:")
		}
	}
	return strings.to_string(b)
}
