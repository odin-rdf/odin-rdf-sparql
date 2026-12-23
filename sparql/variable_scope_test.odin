// Which bindings one part of a query may see of another's.
//
// The solution being built is one row that every operator writes into,
// and that is what makes a join an index probe. SPARQL's operands are
// evaluated apart and see nothing of each other, so wherever a binding
// that is not in scope could be read in that row, it has to be kept out
// of it. Three places did not:
//
//   - A variable a subquery does not project was hidden in the row the
//     subquery handed up and left in the one the operators above went on
//     from: the join beside it probed with it, an EXISTS was asked with
//     it, and `SELECT *` answered it.
//   - A filter in a nested group, over a variable that only one branch of
//     a UNION binds, was evaluated with the outer binding for the others.
//   - What a BIND bound for one solution was still there while the group
//     below it looked for the next.
//
// Answers written out, and then the rule itself: a query and the same
// query with the subquery's hidden variable renamed to one used nowhere
// else are the same query.
package sparql

import "core:slice"
import "core:strings"
import "core:testing"

import rdf "rdf:rdf"
import record "record:record"

// The default graph, and <g1>.
@(private = "file")
DATA :: `@prefix : <http://example/> .
:a :parent :b .
:b :parent :c .
:a :age 1 .
:b :age 2 .
`

// <g2>.
@(private = "file")
OTHER :: `@prefix : <http://example/> .
:x :parent :y .
`

@(private = "file")
Case :: struct {
	about: string,
	query: string,
	want:  []string,
}

// Every ?s, that is :a and :b, with every triple of :parent: what a
// subquery projecting ?s alone answers beside `?o :parent ?k`.
@(private = "file")
PAIRED := []string{"k=b o=a s=a", "k=c o=b s=a", "k=b o=a s=b", "k=c o=b s=b"}

@(test)
test_unprojected_variable_beside_a_pattern :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"on the left of a join",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } } ?o :parent ?k }`,
				PAIRED,
			},
			{
				"on the right of a join",
				`SELECT * WHERE { ?o :parent ?k { SELECT ?s WHERE { ?s :parent ?o } } }`,
				PAIRED,
			},
			{
				"on the left of an OPTIONAL",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } } OPTIONAL { ?o :parent ?k } }`,
				PAIRED,
			},
			{
				"on the left of an OPTIONAL that matches nothing",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } } OPTIONAL { ?o :nope ?k } }`,
				{"s=a", "s=b"},
			},
			{
				"on the right of an OPTIONAL",
				`SELECT * WHERE { ?o :parent ?k OPTIONAL { SELECT ?s WHERE { ?s :parent ?o } } }`,
				PAIRED,
			},
			{
				"on the left of a MINUS, which then shares nothing",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } } MINUS { ?o :parent ?k } }`,
				{"s=a", "s=b"},
			},
			{
				"on the right of a MINUS, which then shares nothing",
				`SELECT * WHERE { ?o :parent ?k MINUS { SELECT ?s WHERE { ?s :parent ?o } } }`,
				{"k=b o=a", "k=c o=b"},
			},
			{
				"in a branch of a UNION",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } } UNION { ?o :age ?n } }`,
				{"s=a", "s=b", "n=1 o=a", "n=2 o=b"},
			},
			{
				"in a branch of a UNION joined with a pattern",
				`SELECT * WHERE { { { SELECT ?s WHERE { ?s :parent ?o } } UNION { VALUES ?s { :z } } } ?o :age ?n }`,
				{"n=1 o=a s=a", "n=2 o=b s=a", "n=1 o=a s=b", "n=2 o=b s=b", "n=1 o=a s=z", "n=2 o=b s=z"},
			},
		},
	)
}

@(test)
test_unprojected_variable_in_an_expression :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"a FILTER",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } } FILTER(!BOUND(?o)) }`,
				{"s=a", "s=b"},
			},
			{
				"a FILTER EXISTS",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } } FILTER EXISTS { ?o :parent :c } }`,
				{"s=a", "s=b"},
			},
			{
				"a FILTER NOT EXISTS",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } } FILTER NOT EXISTS { ?o :parent :c } }`,
				{},
			},
			{
				"an EXISTS in a BIND",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } } BIND(EXISTS { ?o :parent :c } AS ?e) }`,
				{"e=true s=a", "e=true s=b"},
			},
			{
				"a BIND to the same name",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } } BIND(:z AS ?o) }`,
				{"o=z s=a", "o=z s=b"},
			},
			{
				// The LIMIT stops the subquery with ?o still bound in it.
				"a subquery with a LIMIT inside an EXISTS",
				`SELECT * WHERE { ?x :age ?o FILTER EXISTS { SELECT ?s WHERE { ?s :parent ?o } LIMIT 1 } }`,
				{"o=1 x=a", "o=2 x=b"},
			},
		},
	)
}

@(test)
test_unprojected_variable_under_the_solution_modifiers :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"DISTINCT",
				`SELECT * WHERE { { SELECT DISTINCT ?s WHERE { ?s :parent ?o } } ?o :parent ?k }`,
				PAIRED,
			},
			{
				"ORDER BY",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } ORDER BY ?o } ?o :parent ?k }`,
				PAIRED,
			},
			{
				"ORDER BY and LIMIT",
				`SELECT * WHERE { { SELECT ?s WHERE { ?s :parent ?o } ORDER BY ?s LIMIT 1 } ?o :parent ?k }`,
				{"k=b o=a s=a", "k=c o=b s=a"},
			},
			{
				"LIMIT, on the right of a join",
				`SELECT * WHERE { ?o :age ?n { SELECT ?p WHERE { ?s ?p ?o FILTER(?p = :parent) } LIMIT 1 } }`,
				{"n=1 o=a p=parent", "n=2 o=b p=parent"},
			},
			{
				"a GROUP BY whose key is not projected",
				`SELECT * WHERE { { SELECT (COUNT(*) AS ?n) WHERE { ?s :parent ?o } GROUP BY ?o } ?o :age ?m }`,
				{"m=1 n=1 o=a", "m=2 n=1 o=b", "m=1 n=1 o=a", "m=2 n=1 o=b"},
			},
			{
				"in a subquery in a subquery",
				`SELECT * WHERE { { SELECT ?s WHERE { { SELECT ?s ?o WHERE { ?s :parent ?o . ?o :parent ?k } } } } ?o :age ?k }`,
				{"k=1 o=a s=a", "k=2 o=b s=a"},
			},
			{
				"in a subquery, hidden from the one around it",
				`SELECT * WHERE { SELECT ?s ?k WHERE { { SELECT ?s WHERE { ?s :parent ?o } } ?o :parent ?k } }`,
				{"k=b s=a", "k=c s=a", "k=b s=b", "k=c s=b"},
			},
			{
				"a DISTINCT over the answer",
				`SELECT DISTINCT * WHERE { { SELECT ?p WHERE { ?s ?p ?o } } VALUES ?z { 1 } }`,
				{"p=age z=1", "p=parent z=1"},
			},
			{
				"a COUNT(DISTINCT *) over the group",
				`SELECT (COUNT(DISTINCT *) AS ?n) WHERE { { SELECT ?p WHERE { ?s ?p ?o } } VALUES ?z { 1 } }`,
				{"n=2"},
			},
		},
	)
}

// The clause's own graph is no variable of the subquery's, and still has
// to reach the outside (graph_body_test.odin).
@(test)
test_unprojected_variable_under_graph :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"GRAPH <g1>",
				`SELECT * WHERE { GRAPH :g1 { { SELECT ?s WHERE { ?s :parent ?o } } ?o :parent ?k } }`,
				PAIRED,
			},
			{
				"GRAPH ?g",
				`SELECT * WHERE { GRAPH ?g { { SELECT ?s WHERE { ?s :parent ?o } } ?o :parent ?k } }`,
				{
					"g=g1 k=b o=a s=a",
					"g=g1 k=c o=b s=a",
					"g=g1 k=b o=a s=b",
					"g=g1 k=c o=b s=b",
					"g=g2 k=y o=x s=x",
				},
			},
			{
				"out of GRAPH ?g",
				`SELECT * WHERE { GRAPH ?g { SELECT ?s WHERE { ?s :parent ?o } } ?o :age ?n }`,
				{
					"g=g1 n=1 o=a s=a",
					"g=g1 n=2 o=b s=a",
					"g=g1 n=1 o=a s=b",
					"g=g1 n=2 o=b s=b",
					"g=g2 n=1 o=a s=x",
					"g=g2 n=2 o=b s=x",
				},
			},
			{
				"the graph variable is the one not projected",
				`SELECT * WHERE { { SELECT ?s WHERE { GRAPH ?g { ?s :parent ?o } } } GRAPH ?g { ?o :parent :c } }`,
				{"g=g1 o=b s=a", "g=g1 o=b s=b", "g=g1 o=b s=x"},
			},
			{
				"in a nested clause, beside a pattern of the outer one",
				`SELECT * WHERE { GRAPH ?g { GRAPH ?h { SELECT ?s WHERE { ?s :parent ?o } } ?s :parent ?o } }`,
				{"g=g1 h=g1 o=b s=a", "g=g1 h=g1 o=c s=b", "g=g2 h=g2 o=y s=x"},
			},
		},
	)
}

@(test)
test_filter_over_a_variable_not_always_bound :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"bound in one branch of a UNION",
				`SELECT * WHERE { VALUES ?o { :b } { { ?s :parent ?o } UNION { ?s :age ?n } FILTER(!BOUND(?o)) } }`,
				{"n=1 o=b s=a", "n=2 o=b s=b"},
			},
			{
				"bound in one branch, and compared",
				`SELECT * WHERE { VALUES ?o { :b } { { ?s :parent ?o } UNION { ?s :age ?n } FILTER(?o = :b) } }`,
				{"o=b s=a"},
			},
			{
				"UNDEF in one row of a VALUES",
				`SELECT * WHERE { VALUES ?o { :b } { VALUES (?s ?o) { (:a UNDEF) (:b :b) } FILTER(!BOUND(?o)) } }`,
				{"o=b s=a"},
			},
		},
	)
}

// A filter whose variables every solution binds goes on being probed. The
// answers are the same either way, so the plan is what is asserted.
@(test)
test_filter_over_a_variable_always_bound_is_probed :: proc(t: ^testing.T) {
	d: Test_DB
	defer test_db_close(&d)
	if !load(t, &d) {
		return
	}
	snap, pinned := test_db_snap(t, &d)
	if !pinned {
		return
	}
	groups := [?]string {
		`?s :parent ?o FILTER(?o != :c)`,
		`{ ?s :parent ?o } UNION { ?s :age ?o } FILTER(?o != :c)`,
		// A branch that can match nothing leaves nothing unbound.
		`{ ?s :parent ?o } UNION { ?s :nope ?n } FILTER(?o != :c)`,
		`VALUES ?o { :b :nowhere } ?s :parent ?o FILTER(?o != :c)`,
		`?s :parent+ ?o FILTER(?o != :c)`,
	}
	for group in groups {
		query := strings.concatenate({PREFIX, `SELECT * WHERE { ?s :age ?n { `, group, ` } }`}, context.temp_allocator)
		p: Parser
		parser_init(&p, transmute([]byte)query, TEST_BASE)
		defer parser_destroy(&p)
		_, parsed := parse(&p)
		algebra, translated := translate(&p)
		if !testing.expectf(t, parsed && translated, "did not parse: %s", group) {
			continue
		}
		q: Query
		defer query_destroy(&q)
		if !testing.expectf(t, query_init(&q, algebra, snap, parser_base(&p)), "not supported: %s", group) {
			continue
		}
		for node in q.exec.nodes {
			testing.expectf(t, node.kind != .Materialized, "{{ %s }} is collected", group)
		}
	}
}

@(test)
test_bind_is_not_seen_below_it :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"by a MINUS that uses the name",
				`SELECT * WHERE { VALUES ?k { 1 2 } MINUS { VALUES ?s { :a } BIND(?s AS ?o) } BIND(:a AS ?o) }`,
				{"k=1 o=a", "k=2 o=a"},
			},
			{
				"by a nested group's filter",
				`SELECT * WHERE { { ?s :parent ?x FILTER(!BOUND(?o)) } BIND(:z AS ?o) }`,
				{"o=z s=a x=b", "o=z s=b x=c"},
			},
		},
	)
}

// The rule asked directly. `?#` is the variable the subquery hides: once
// it is ?o, which the group around it uses too, and once a name of its own.
@(test)
test_unprojected_variable_is_as_good_as_renamed :: proc(t: ^testing.T) {
	subqueries := [?]string {
		`SELECT ?s WHERE { ?s :parent ?# }`,
		`SELECT DISTINCT ?s WHERE { ?s ?p ?# }`,
		`SELECT ?s WHERE { ?s :parent ?# } LIMIT 1`,
		`SELECT ?s WHERE { ?s :parent ?# } ORDER BY DESC(?#) LIMIT 1`,
		`SELECT ?s WHERE { ?s :parent ?# } ORDER BY ?# OFFSET 1`,
		`SELECT ?s (COUNT(?#) AS ?c) WHERE { ?s ?p ?# } GROUP BY ?s`,
		`SELECT (COUNT(*) AS ?c) WHERE { ?s :parent ?# } GROUP BY ?#`,
		`SELECT ?s WHERE { { SELECT ?s ?# WHERE { ?s :parent ?# } } }`,
		`SELECT ?s WHERE { ?s :age ?m OPTIONAL { ?# :parent ?s } }`,
		`SELECT ?s WHERE { ?s :parent+ ?# }`,
		`SELECT ?s WHERE { VALUES (?s ?#) { (:a :b) (:b UNDEF) } }`,
		`SELECT ?s WHERE { GRAPH :g2 { ?s :parent ?# } }`,
	}
	groups := [?][2]string {
		{`{ `, ` } ?o :parent ?k`},
		{`?o :parent ?k { `, ` }`},
		{`{ `, ` } OPTIONAL { ?o :parent ?k }`},
		{`?o :parent ?k OPTIONAL { `, ` }`},
		{`{ `, ` } MINUS { ?s :parent ?o }`},
		{`?s :parent ?o MINUS { `, ` }`},
		{`{ { `, ` } UNION { ?s :age ?o } } ?s :parent ?k`},
		{`{ ?s :age ?o } UNION { `, ` }`},
		{`{ `, ` } FILTER EXISTS { ?o :parent :c }`},
		{`{ `, ` } FILTER(!BOUND(?o))`},
		{`{ `, ` } BIND(:z AS ?o)`},
		{`?s :parent ?o FILTER EXISTS { `, ` }`},
		{`?s :parent ?o FILTER EXISTS { { `, ` } ?o :parent ?k }`},
		{`{ SELECT * WHERE { { `, ` } ?o :age ?k } }`},
	}
	queries := [?][2]string {
		{`SELECT * WHERE { `, ` }`},
		{`SELECT DISTINCT * WHERE { `, ` }`},
		{`SELECT (COUNT(DISTINCT *) AS ?total) WHERE { `, ` }`},
		{`SELECT * WHERE { GRAPH :g1 { `, ` } }`},
		{`SELECT * WHERE { GRAPH ?g { `, ` } }`},
		{`SELECT * WHERE { GRAPH ?g { `, ` } ?o :age ?j }`},
	}
	d: Test_DB
	defer test_db_close(&d)
	if !load(t, &d) {
		return
	}
	for query in queries {
		for group in groups {
			for subquery in subqueries {
				text := strings.concatenate(
					{query[0], group[0], subquery, group[1], query[1]},
					context.temp_allocator,
				)
				shared, _ := strings.replace_all(text, "?#", "?o", context.temp_allocator)
				renamed, _ := strings.replace_all(text, "?#", "?hidden", context.temp_allocator)
				got := solve(t, &d, shared)
				defer destroy_rows(&got)
				want := solve(t, &d, renamed)
				defer destroy_rows(&want)
				testing.expectf(t, slice.equal(got[:], want[:]), "%s:\n got  %v\n want %v", shared, got, want)
			}
		}
	}
}

// --- helpers --------------------------------------------------------

@(private = "file")
PREFIX :: `PREFIX : <http://example/>
`

@(private = "file")
load :: proc(t: ^testing.T, d: ^Test_DB, loc := #caller_location) -> bool {
	return(
		test_db_open(t, d, "variable-scope", loc = loc) &&
		test_db_load(t, d, DATA, loc = loc) &&
		test_db_load(t, d, DATA, rdf.IRI("http://example/g1"), loc = loc) &&
		test_db_load(t, d, OTHER, rdf.IRI("http://example/g2"), loc = loc) \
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
		rows := solve(t, &d, c.query, loc)
		defer destroy_rows(&rows)
		want := slice.clone(c.want, context.temp_allocator)
		slice.sort(want)
		testing.expectf(t, slice.equal(rows[:], want), "%s:\n got  %v\n want %v", c.about, rows, want, loc = loc)
	}
}

// solve returns a query's solutions sorted, as nothing here orders them.
@(private = "file")
solve :: proc(t: ^testing.T, d: ^Test_DB, query: string, loc := #caller_location) -> [dynamic]string {
	text := strings.concatenate({PREFIX, query}, context.temp_allocator)
	rows, _ := test_solve(t, d, text, render_bindings, loc)
	slice.sort(rows[:])
	return rows
}

// render_bindings writes `o=b s=a`: every variable bound, in name order, an
// IRI without its namespace and a literal by its lexical form.
@(private = "file")
render_bindings :: proc(q: ^Query, row: []record.Term_ID, names: []string, internal: []bool) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for id, slot in row {
		if id == UNBOUND || internal[slot] {
			continue
		}
		text: string
		#partial switch v in query_term(q, id) {
		case rdf.IRI:
			text = strings.trim_prefix(string(v), "http://example/")
		case rdf.Literal:
			text = v.lexical
		}
		append(&parts, strings.concatenate({names[slot], "=", text}, context.temp_allocator))
	}
	slice.sort(parts[:])
	return strings.join(parts[:], " ")
}
