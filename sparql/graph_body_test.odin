// `GRAPH ?g { P }` evaluates P once per named graph, whatever P is.
//
// §18.5 defines the clause as the union, over the named graphs, of P
// evaluated in that graph and joined with ?g bound to it. The engine
// evaluates P once over all of them and lets the triple patterns bind the
// graph, which is the same thing only where a triple pattern matched for
// every solution and nothing in P collapses the solutions of different
// graphs into one. Wherever that failed the answer was wrong and nothing
// said so: an OPTIONAL that matched nothing in a graph lost the graph, a
// VALUES row in a UNION came back once and with ?g unbound, a subquery on
// the right of a MINUS removed solutions of graphs it had not matched in,
// and one LIMIT served every graph.
//
// Three kinds of test. Placements with the answer written out; the
// definition itself, run over every pairing of a set of patterns under a
// set of operators; and what the clause ranges over.
package sparql

import "core:slice"
import "core:strings"
import "core:testing"

import rdf "rdf:rdf"
import record "record:record"

@(private = "file")
PREFIXES :: `PREFIX : <http://example/>
PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#>
`

@(private = "file")
G1 :: `@prefix : <http://example/> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
:a :parent :root .
:b :parent :a .
:root rdfs:label "root" .
:a rdfs:label "a" .
:b rdfs:label "b" .
`

@(private = "file")
G2 :: `@prefix : <http://example/> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
:c :parent :b .
:c rdfs:label "c" .
`

// The default graph is not a named one, so nothing here may show under a
// GRAPH clause.
@(private = "file")
DEFAULT :: `@prefix : <http://example/> .
:d :parent :a .
:d :in :g2 .
`

@(private = "file")
Case :: struct {
	about: string,
	query: string,
	want:  []string,
}

// The three queries the defect was found with.
@(test)
test_graph_body_with_a_branch_that_matches_nothing :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"an OPTIONAL with nothing on its left",
				`SELECT ?g ?s WHERE { GRAPH ?g { OPTIONAL { ?s :parent :root } } }`,
				{"g=g1 s=a", "g=g2"},
			},
			{
				"a UNION with a VALUES branch",
				`SELECT ?g ?s WHERE { GRAPH ?g { { ?s :parent :root } UNION { VALUES ?s { :z } } } }`,
				{"g=g1 s=a", "g=g1 s=z", "g=g2 s=z"},
			},
			{
				"a subquery on the right of a MINUS",
				`SELECT ?g ?s WHERE { GRAPH ?g { ?s rdfs:label ?l MINUS { SELECT ?s WHERE { :c :parent ?s } } } }`,
				{"g=g1 s=a", "g=g1 s=b", "g=g1 s=root", "g=g2 s=c"},
			},
		},
	)
}

@(test)
test_graph_body_without_a_triple_pattern :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{"an empty group", `SELECT ?g WHERE { GRAPH ?g { } }`, {"g=g1", "g=g2"}},
			{"a BIND", `SELECT ?g ?x WHERE { GRAPH ?g { BIND(:z AS ?x) } }`, {"g=g1 x=z", "g=g2 x=z"}},
			{"a VALUES", `SELECT ?g ?x WHERE { GRAPH ?g { VALUES ?x { :z } } }`, {"g=g1 x=z", "g=g2 x=z"}},
			{
				"a MINUS with nothing on its left, so nothing shared",
				`SELECT ?g WHERE { GRAPH ?g { MINUS { ?s :parent ?o } } }`,
				{"g=g1", "g=g2"},
			},
			{
				"a FILTER EXISTS",
				`SELECT ?g WHERE { GRAPH ?g { FILTER EXISTS { ?s :parent :root } } }`,
				{"g=g1"},
			},
			{
				"a FILTER NOT EXISTS",
				`SELECT ?g WHERE { GRAPH ?g { FILTER NOT EXISTS { ?s :parent :root } } }`,
				{"g=g2"},
			},
			{
				"a VALUES under a FILTER EXISTS, which is asked in each graph",
				`SELECT ?g ?s WHERE { GRAPH ?g { VALUES ?s { :a :c } FILTER EXISTS { ?s :parent ?o } } }`,
				{"g=g1 s=a", "g=g2 s=c"},
			},
			{
				"a nested GRAPH naming one graph",
				`SELECT ?g ?s WHERE { GRAPH ?g { GRAPH :g2 { ?s :parent ?o } } }`,
				{"g=g1 s=c", "g=g2 s=c"},
			},
			{
				"a nested GRAPH over another variable",
				`SELECT ?g ?h ?s WHERE { GRAPH ?g { GRAPH ?h { ?s :parent :root } } }`,
				{"g=g1 h=g1 s=a", "g=g2 h=g1 s=a"},
			},
			{
				"a nested GRAPH over the same variable",
				`SELECT ?g ?s WHERE { GRAPH ?g { GRAPH ?g { ?s :parent :b } } }`,
				{"g=g2 s=c"},
			},
		},
	)
}

@(test)
test_graph_body_nested_operators :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"an OPTIONAL in an OPTIONAL",
				`SELECT ?g ?s WHERE { GRAPH ?g { OPTIONAL { OPTIONAL { ?s :parent :root } } } }`,
				{"g=g1 s=a", "g=g2"},
			},
			{
				"an OPTIONAL in one branch of a UNION",
				`SELECT ?g ?s WHERE { GRAPH ?g { { OPTIONAL { ?s :parent :root } } UNION { ?s :parent :b } } }`,
				{"g=g1 s=a", "g=g2", "g=g2 s=c"},
			},
			{
				"a UNION with a VALUES branch in an OPTIONAL",
				`SELECT ?g ?s ?o WHERE { GRAPH ?g { ?s rdfs:label ?l OPTIONAL { { ?s :parent ?o } UNION { VALUES ?o { :z } } } } }`,
				{
					"g=g1 o=a s=b",
					"g=g1 o=root s=a",
					"g=g1 o=z s=a",
					"g=g1 o=z s=b",
					"g=g1 o=z s=root",
					"g=g2 o=b s=c",
					"g=g2 o=z s=c",
				},
			},
			{
				"a UNION with a VALUES branch, joined with a pattern",
				`SELECT ?g ?s ?o WHERE { GRAPH ?g { { ?s :parent :root } UNION { VALUES ?s { :c } } ?s :parent ?o } }`,
				{"g=g1 o=root s=a", "g=g2 o=b s=c"},
			},
			{
				"an OPTIONAL alone on the right of a MINUS",
				`SELECT ?g ?s WHERE { GRAPH ?g { ?s rdfs:label ?l MINUS { OPTIONAL { ?s :parent :root } } } }`,
				{"g=g1 s=b", "g=g1 s=root", "g=g2 s=c"},
			},
			{
				"a UNION with a VALUES branch on the right of a MINUS",
				`SELECT ?g ?s WHERE { GRAPH ?g { ?s rdfs:label ?l MINUS { { ?s :parent :root } UNION { VALUES ?s { :b } } } } }`,
				{"g=g1 s=root", "g=g2 s=c"},
			},
			{
				// The EXISTS pattern holds an OPTIONAL, so it is collected
				// before the query runs, and so is the MINUS's right side,
				// which needs it.
				"an EXISTS that is collected, on the right of a MINUS",
				`SELECT ?g ?s WHERE { GRAPH ?g { ?s rdfs:label ?l MINUS { ?s rdfs:label ?l FILTER EXISTS { ?s :parent ?x OPTIONAL { ?x :nope ?y } } } } }`,
				{"g=g1 s=root"},
			},
			{
				// :b has its label in g1 and is the parent of :c in g2.
				"a subquery in an EXISTS is asked in the solution's graph",
				`SELECT ?g ?s WHERE { GRAPH ?g { ?s rdfs:label ?l FILTER EXISTS { { SELECT ?s WHERE { :c :parent ?s } } } } }`,
				{},
			},
			{
				"a negated property set does not match in the default graph",
				`SELECT ?g ?s WHERE { GRAPH ?g { { ?s !rdfs:label ?o } UNION { ?s rdfs:label "c" } } }`,
				{"g=g1 s=a", "g=g1 s=b", "g=g2 s=c", "g=g2 s=c"},
			},
		},
	)
}

@(test)
test_graph_body_subqueries :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"joined with a pattern of the same graph",
				`SELECT ?g ?s WHERE { GRAPH ?g { ?s rdfs:label ?l { SELECT ?s WHERE { :c :parent ?s } } } }`,
				{},
			},
			{
				"an aggregate over a graph with nothing to count",
				`SELECT ?g ?n WHERE { GRAPH ?g { SELECT (COUNT(*) AS ?n) WHERE { ?s :parent :root } } }`,
				{`g=g1 n=1`, `g=g2 n=0`},
			},
			{
				"an aggregate beside a pattern counts its own graph",
				`SELECT ?g ?s ?n WHERE { GRAPH ?g { ?s :parent ?o { SELECT (COUNT(*) AS ?n) WHERE { ?x :parent ?y } } } }`,
				{"g=g1 n=2 s=a", "g=g1 n=2 s=b", "g=g2 n=1 s=c"},
			},
			{
				"every group of a GROUP BY",
				`SELECT ?g ?s ?n WHERE { GRAPH ?g { SELECT ?s (COUNT(*) AS ?n) WHERE { ?s ?p ?o } GROUP BY ?s } }`,
				{"g=g1 n=1 s=root", "g=g1 n=2 s=a", "g=g1 n=2 s=b", "g=g2 n=2 s=c"},
			},
			{
				"every solution of an ORDER BY",
				`SELECT ?g ?s WHERE { GRAPH ?g { SELECT ?s WHERE { ?s rdfs:label ?l } ORDER BY ?s } }`,
				{"g=g1 s=a", "g=g1 s=b", "g=g1 s=root", "g=g2 s=c"},
			},
			{
				"a LIMIT is per graph",
				`SELECT ?g ?l WHERE { GRAPH ?g { SELECT * WHERE { ?s rdfs:label ?l } ORDER BY ?l LIMIT 1 } }`,
				{"g=g1 l=a", "g=g2 l=c"},
			},
			{
				"a LIMIT with no ORDER BY and no projection",
				`SELECT ?g WHERE { GRAPH ?g { SELECT * WHERE { ?s rdfs:label ?l } LIMIT 1 } }`,
				{"g=g1", "g=g2"},
			},
			{
				"a LIMIT on the right of a MINUS",
				`SELECT ?g ?s WHERE { GRAPH ?g { ?s rdfs:label ?l MINUS { SELECT ?s WHERE { ?s rdfs:label ?m } ORDER BY ?s LIMIT 1 } } }`,
				{"g=g1 s=b", "g=g1 s=root"},
			},
			{
				"a DISTINCT keeps what two graphs share",
				`SELECT ?g ?p WHERE { GRAPH ?g { SELECT DISTINCT ?p WHERE { ?s ?p ?o FILTER(?p = :parent) } } }`,
				{"g=g1 p=parent", "g=g2 p=parent"},
			},
			{
				// Two predicates in :g2 whichever graph the count is for, and
				// two :parent triples in g1 and one in g2 to pair them with.
				"a DISTINCT inside a subquery that is run per graph",
				`SELECT ?g ?n WHERE { GRAPH ?g { SELECT (COUNT(*) AS ?n) WHERE { GRAPH :g2 { SELECT DISTINCT ?p WHERE { ?s ?p ?o } } ?x :parent ?y } } }`,
				{"g=g1 n=4", "g=g2 n=2"},
			},
		},
	)
}

// ?g is not in scope inside the clause, and what it is bound to outside
// is joined with the graph (Plan_Graph_Bind).
@(test)
test_graph_body_and_the_graph_variable :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"bound outside, once to a term that names no graph",
				`SELECT ?g ?s WHERE { VALUES ?g { :g1 :nowhere } GRAPH ?g { OPTIONAL { ?s :parent :b } } }`,
				{"g=g1"},
			},
			{
				"bound outside by a pattern",
				`SELECT ?g ?s WHERE { :d :in ?g GRAPH ?g { { ?s :parent :b } UNION { VALUES ?s { :z } } } }`,
				{"g=g2 s=c", "g=g2 s=z"},
			},
			{
				"the clause run once per outer solution",
				`SELECT ?k ?g WHERE { VALUES ?k { 1 2 3 } GRAPH ?g { } }`,
				{"g=g1 k=1", "g=g1 k=2", "g=g1 k=3", "g=g2 k=1", "g=g2 k=2", "g=g2 k=3"},
			},
			{
				"bound inside by a BIND",
				`SELECT ?g WHERE { GRAPH ?g { BIND(:g1 AS ?g) } }`,
				{"g=g1"},
			},
			{
				"bound inside by a VALUES",
				`SELECT ?g WHERE { GRAPH ?g { VALUES ?g { :g2 :z } } }`,
				{"g=g2"},
			},
			{
				"read inside, where it is unbound",
				`SELECT ?g ?x WHERE { GRAPH ?g { BIND(?g AS ?x) } }`,
				{"g=g1", "g=g2"},
			},
			{
				"read inside, where it is unbound although bound outside",
				`SELECT ?g ?s WHERE { VALUES ?g { :g1 } GRAPH ?g { ?s :parent :root FILTER(!BOUND(?g)) } }`,
				{"g=g1 s=a"},
			},
			{
				"the clause in an OPTIONAL",
				`SELECT ?g ?s WHERE { VALUES ?k { 1 } OPTIONAL { GRAPH ?g { OPTIONAL { ?s :parent :root } } } }`,
				{"g=g1 s=a", "g=g2"},
			},
		},
	)
}

// The definition, asked directly: over every pairing of these patterns
// under these operators, GRAPH ?g answers what GRAPH <g1> and GRAPH <g2>
// answer between them. Naming the graph takes none of the machinery that
// is on trial, since the body then matches in one graph from the start.
@(test)
test_graph_body_is_the_union_over_the_graphs :: proc(t: ^testing.T) {
	parts := [?]string {
		`?s :parent ?o`,
		`?s :parent :root`,
		`?s rdfs:label ?l`,
		`:c :parent ?s`,
		`?s :parent* ?o`,
		`?s !rdfs:label ?o`,
		`VALUES ?s { :a :c :z }`,
		`BIND(:a AS ?s)`,
		`OPTIONAL { ?s :parent :root }`,
		`{ ?s :parent :root } UNION { VALUES ?s { :b } }`,
		`FILTER NOT EXISTS { ?s :parent :b }`,
		`{ SELECT ?s WHERE { ?s rdfs:label ?m } ORDER BY ?s LIMIT 1 }`,
		`{ SELECT ?s (COUNT(*) AS ?n) WHERE { ?s ?p ?q } GROUP BY ?s }`,
		`{ SELECT DISTINCT ?s WHERE { ?s ?p ?q } }`,
		`GRAPH :g2 { ?s :parent ?o }`,
		``,
	}
	shapes := [?][3]string {
		{`{ `, ` } { `, ` }`},
		{`{ `, ` } UNION { `, ` }`},
		{`{ `, ` } OPTIONAL { `, ` }`},
		{`{ `, ` } MINUS { `, ` }`},
		{`{ `, ` } FILTER EXISTS { `, ` }`},
		{`?s ?p ?x OPTIONAL { { `, ` } MINUS { `, ` } }`},
	}
	d: Test_DB
	defer test_db_close(&d)
	if !load(t, &d) {
		return
	}
	for shape in shapes {
		for left in parts {
			for right in parts {
				body := strings.concatenate({shape[0], left, shape[1], right, shape[2]}, context.temp_allocator)
				got := solve(t, &d, {`SELECT ?g ?s ?o ?l ?n ?x WHERE { GRAPH ?g { `, body, ` } }`})
				defer destroy_rows(&got)
				want := solve(t, &d, {`SELECT ?g ?s ?o ?l ?n ?x WHERE { GRAPH :g1 { `, body, ` } BIND(:g1 AS ?g) }`})
				defer destroy_rows(&want)
				rest := solve(t, &d, {`SELECT ?g ?s ?o ?l ?n ?x WHERE { GRAPH :g2 { `, body, ` } BIND(:g2 AS ?g) }`})
				append(&want, ..rest[:])
				delete(rest)
				slice.sort(want[:])
				testing.expectf(
					t,
					slice.equal(got[:], want[:]),
					"GRAPH ?g {{ %s }}:\n got  %v\n want %v",
					body,
					got,
					want,
				)
			}
		}
	}
}

// With no named graph there is nothing to range over, and so no solution
// even from a body that needs no data.
@(test)
test_graph_body_over_no_named_graph :: proc(t: ^testing.T) {
	d: Test_DB
	defer test_db_close(&d)
	if !test_db_open(t, &d, "graph-body-default") || !test_db_load(t, &d, DEFAULT) {
		return
	}
	for body in BODIES {
		rows := solve(t, &d, {`SELECT * WHERE { GRAPH ?g { `, body, ` } }`})
		defer destroy_rows(&rows)
		testing.expectf(t, len(rows) == 0, "GRAPH ?g {{ %s }}: got %v", body, rows)
	}
}

// The clause ranges over the named graphs the query may read. Each of
// these bodies answers in g1 and in g2, and may be seen to only in g2.
@(test)
test_graph_body_respects_the_graph_set :: proc(t: ^testing.T) {
	d: Test_DB
	defer test_db_close(&d)
	if !load(t, &d) {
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
	for body in BODIES {
		rows := solve(t, &d, {`SELECT DISTINCT ?g WHERE { GRAPH ?g { `, body, ` } }`}, .Set, {g2})
		defer destroy_rows(&rows)
		testing.expectf(t, slice.equal(rows[:], []string{"g=g2"}), "GRAPH ?g {{ %s }}: got %v", body, rows)
	}
}

// A graph scan reads the store, so a body that finds its graphs by
// matching must not be given one. This is the cost of the ordinary query,
// and no answer would show it.
@(test)
test_graph_body_of_patterns_scans_for_no_graph :: proc(t: ^testing.T) {
	d: Test_DB
	defer test_db_close(&d)
	if !load(t, &d) {
		return
	}
	snap, pinned := test_db_snap(t, &d)
	if !pinned {
		return
	}
	bodies := [?]string {
		`?s :parent ?o . ?o rdfs:label ?l`,
		`?s :parent ?o FILTER(?s != ?o)`,
		`?s :parent ?o OPTIONAL { ?o rdfs:label ?l }`,
		`?s :parent ?o MINUS { ?s rdfs:label "a" }`,
		`{ ?s :parent ?o } UNION { ?s rdfs:label ?o }`,
		`?s :parent ?o BIND(?o AS ?x)`,
		`VALUES ?s { :a } ?s :parent ?o`,
		`?s :parent ?o VALUES ?s { :a }`,
		`BIND(:a AS ?s) ?s :parent ?o`,
		`{ { ?s :parent :root } UNION { VALUES ?s { :c } } } ?s :parent ?o`,
		`?s :parent ?o FILTER EXISTS { ?o :parent ?x }`,
		`?s :parent ?o { SELECT ?s WHERE { ?s rdfs:label ?m } }`,
		`?s !rdfs:label ?o`,
	}
	for body in bodies {
		query := strings.concatenate({PREFIXES, `SELECT * WHERE { GRAPH ?g { `, body, ` } }`}, context.temp_allocator)
		p: Parser
		parser_init(&p, transmute([]byte)query, TEST_BASE)
		defer parser_destroy(&p)
		_, parsed := parse(&p)
		algebra, translated := translate(&p)
		if !testing.expectf(t, parsed && translated, "did not parse: %s", body) {
			continue
		}
		q: Query
		defer query_destroy(&q)
		if !testing.expectf(t, query_init(&q, algebra, snap, parser_base(&p)), "not supported: %s", body) {
			continue
		}
		for node in q.exec.nodes {
			testing.expectf(t, node.kind != .Graph_Scan, "GRAPH ?g {{ %s }} scans for its graphs", body)
		}
	}
}

// --- helpers --------------------------------------------------------

// Bodies that answer in every graph there is, and match a triple for few
// or none of their solutions.
@(private = "file")
BODIES := [?]string {
	``,
	`VALUES ?x { :z }`,
	`BIND(:z AS ?x)`,
	`OPTIONAL { ?s :parent :nobody }`,
	`{ ?s :parent :root } UNION { VALUES ?s { :z } }`,
	`SELECT (COUNT(*) AS ?n) WHERE { ?s :parent :root }`,
	`FILTER NOT EXISTS { ?s :parent :nobody }`,
	`FILTER NOT EXISTS { ?s :parent ?s }`,
}

@(private = "file")
load :: proc(t: ^testing.T, d: ^Test_DB, loc := #caller_location) -> bool {
	return(
		test_db_open(t, d, "graph-body", loc = loc) &&
		test_db_load(t, d, G1, rdf.IRI("http://example/g1"), loc = loc) &&
		test_db_load(t, d, G2, rdf.IRI("http://example/g2"), loc = loc) &&
		test_db_load(t, d, DEFAULT, loc = loc) \
	)
}

@(private = "file")
expect_cases :: proc(t: ^testing.T, cases: []Case, loc := #caller_location) {
	d: Test_DB
	defer test_db_close(&d)
	if !load(t, &d, loc) {
		return
	}
	for c in cases {
		rows := solve(t, &d, {c.query}, loc = loc)
		defer destroy_rows(&rows)
		want := slice.clone(c.want, context.temp_allocator)
		slice.sort(want)
		testing.expectf(t, slice.equal(rows[:], want), "%s:\n got  %v\n want %v", c.about, rows, want, loc = loc)
	}
}

// solve runs a query given in pieces and returns its solutions sorted:
// nothing fixes the order a GRAPH ?g clause meets its graphs in.
@(private = "file")
solve :: proc(
	t: ^testing.T,
	d: ^Test_DB,
	pieces: []string,
	scope := record.Graph_Scope.All,
	graphs: []record.Term_ID = nil,
	loc := #caller_location,
) -> [dynamic]string {
	query := strings.concatenate({PREFIXES, strings.concatenate(pieces, context.temp_allocator)}, context.temp_allocator)
	rows, _ := test_solve(t, d, query, render_short, loc, scope, graphs)
	slice.sort(rows[:])
	return rows
}

// render_short writes `g=g1 s=a`: the bindings in variable-name order, an
// IRI by what follows the last `/` or `#` and a literal by its lexical form.
@(private = "file")
render_short :: proc(q: ^Query, row: []record.Term_ID, names: []string, internal: []bool) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for id, slot in row {
		if id == UNBOUND || internal[slot] {
			continue
		}
		text: string
		#partial switch v in query_term(q, id) {
		case rdf.IRI:
			text = string(v)[strings.last_index_any(string(v), "/#") + 1:]
		case rdf.Literal:
			text = v.lexical
		}
		append(&parts, strings.concatenate({names[slot], "=", text}, context.temp_allocator))
	}
	slice.sort(parts[:])
	return strings.join(parts[:], " ")
}
