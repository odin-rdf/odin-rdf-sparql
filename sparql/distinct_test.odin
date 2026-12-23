// What makes two solutions the same.
//
// A solution binds the query's variables and nothing else. The row it is
// built in holds more: what each blank node of a pattern matched, the
// middle of a sequence path, the graph a GRAPH ?g clause is reading.
// DISTINCT and COUNT(DISTINCT *) compared all of it, so
//
//	SELECT DISTINCT * WHERE { [] ?p [] }
//
// answered ?p once for every triple. Without DISTINCT every match still
// counts, blank nodes or not.
//
// Answers written out, and then the rule itself: a blank node in a pattern
// is a variable nobody can name, so naming it and projecting it away is the
// same query, and DISTINCT is the answer without it with the repeats gone.
package sparql

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

import rdf "rdf:rdf"
import record "record:record"

// The default graph, and <g1>.
@(private = "file")
DATA :: `@prefix : <http://example/> .
:a :knows :b , :c .
:b :knows :c .
:c :likes :a .
`

// <g2>.
@(private = "file")
OTHER :: `@prefix : <http://example/> .
:a :knows :x .
:b :knows :y .
:x :likes :b .
`

// <g3>.
@(private = "file")
SHAPES :: `@prefix : <http://example/> .
:a :list ( :x :y ) .
:b :list ( :x :y ) .
:c :says <<( :a :knows :b )>> , <<( :a :knows :c )>> .
`

@(private = "file")
Case :: struct {
	about: string,
	query: string,
	want:  []string,
}

@(test)
test_distinct_does_not_compare_blank_nodes :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{"anonymous", `SELECT DISTINCT * WHERE { [] ?p [] }`, {"p=knows", "p=likes"}},
			{"labelled", `SELECT DISTINCT * WHERE { _:x ?p _:y }`, {"p=knows", "p=likes"}},
			{
				"labelled, and joining two patterns",
				`SELECT DISTINCT * WHERE { _:x :knows ?o . _:x ?p _:y }`,
				{"o=b p=knows", "o=c p=knows"},
			},
			{"no variable at all", `SELECT DISTINCT * WHERE { [] :knows [] }`, {""}},
			{"a variable by name", `SELECT DISTINCT ?p WHERE { [] ?p [] }`, {"p=knows", "p=likes"}},
			{"a property list", `SELECT DISTINCT * WHERE { [ :knows ?o ] }`, {"o=b", "o=c"}},
			{
				"a property list in one",
				`SELECT DISTINCT * WHERE { [ ?p [ ?q [] ] ] }`,
				{"p=knows q=knows", "p=knows q=likes", "p=likes q=knows"},
			},
			{
				"a collection",
				`SELECT DISTINCT * WHERE { GRAPH :g3 { [] :list ( ?i ?j ) } }`,
				{"i=x j=y"},
			},
			{
				"a collection, partly named",
				`SELECT DISTINCT * WHERE { GRAPH :g3 { [] :list ( [] ?j ) } }`,
				{"j=y"},
			},
			{
				"a triple term",
				`SELECT DISTINCT * WHERE { GRAPH :g3 { ?x :says <<( ?s ?p [] )>> } }`,
				{"p=knows s=a x=c"},
			},
			{
				"REDUCED, which is evaluated as DISTINCT",
				`SELECT REDUCED * WHERE { [] ?p [] }`,
				{"p=knows", "p=likes"},
			},
		},
	)
}

@(test)
test_distinct_does_not_compare_the_middle_of_a_path :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"a sequence",
				`SELECT DISTINCT * WHERE { ?s :knows/^:knows ?o }`,
				{"o=a s=a", "o=b s=a", "o=a s=b", "o=b s=b"},
			},
			{
				"a sequence from a blank node",
				`SELECT DISTINCT * WHERE { [] :knows/:likes ?o }`,
				{"o=a"},
			},
			{"one or more", `SELECT DISTINCT * WHERE { [] :knows+ ?o }`, {"o=b", "o=c"}},
			{
				"a repeat in a sequence",
				`SELECT DISTINCT * WHERE { ?s :knows*/:likes ?o }`,
				{"o=a s=a", "o=a s=b", "o=a s=c"},
			},
		},
	)
}

@(test)
test_distinct_compares_across_operators :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"OPTIONAL",
				`SELECT DISTINCT * WHERE { [] ?p ?o OPTIONAL { ?o ?q [] } }`,
				{"o=b p=knows q=knows", "o=c p=knows q=likes", "o=a p=likes q=knows"},
			},
			{
				"OPTIONAL that matches nothing",
				`SELECT DISTINCT * WHERE { ?s :knows [] OPTIONAL { ?s :likes ?q } }`,
				{"s=a", "s=b"},
			},
			{
				"UNION, whose branches have different blank nodes",
				`SELECT DISTINCT * WHERE { { [] :knows ?o } UNION { ?o :likes [] } }`,
				{"o=b", "o=c"},
			},
			{
				"ORDER BY and LIMIT, which count what is left",
				`SELECT DISTINCT * WHERE { [] ?p [] } ORDER BY ?p LIMIT 2`,
				{"p=knows", "p=likes"},
			},
			{
				"ORDER BY and OFFSET",
				`SELECT DISTINCT * WHERE { [] ?p [] } ORDER BY ?p OFFSET 1`,
				{"p=likes"},
			},
			{
				"LIMIT over a single distinct solution",
				`SELECT DISTINCT * WHERE { ?s :knows [] FILTER(?s = :a) } LIMIT 5`,
				{"s=a"},
			},
			{
				"a subquery, joined",
				`SELECT * WHERE { ?s :likes ?o { SELECT DISTINCT * WHERE { ?o :knows [] } } }`,
				{"o=a s=c"},
			},
			{
				"a subquery with a LIMIT",
				`SELECT * WHERE { { SELECT DISTINCT * WHERE { [] ?p [] } ORDER BY ?p LIMIT 2 } }`,
				{"p=knows", "p=likes"},
			},
		},
	)
}

@(test)
test_distinct_under_graph :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"the graph is a variable of the query",
				`SELECT DISTINCT * WHERE { GRAPH ?g { ?s :knows [] } }`,
				{"g=g1 s=a", "g=g1 s=b", "g=g2 s=a", "g=g2 s=b"},
			},
			{
				"the graph is not projected",
				`SELECT DISTINCT ?s WHERE { GRAPH ?g { ?s :knows [] } }`,
				{"s=a", "s=b"},
			},
			{
				"the graph is hidden by a subquery",
				`SELECT DISTINCT * WHERE { { SELECT ?s WHERE { GRAPH ?g { ?s :knows [] } } } }`,
				{"s=a", "s=b"},
			},
			{
				"a subquery in the clause is distinct graph by graph",
				`SELECT * WHERE { GRAPH ?g { SELECT DISTINCT * WHERE { ?s :knows [] } } }`,
				{"g=g1 s=a", "g=g1 s=b", "g=g2 s=a", "g=g2 s=b"},
			},
			{
				"a subquery in the clause beside a pattern",
				`SELECT * WHERE { GRAPH ?g { ?o :likes [] { SELECT DISTINCT ?s WHERE { ?s :knows [] } } } }`,
				{"g=g1 o=c s=a", "g=g1 o=c s=b", "g=g2 o=x s=a", "g=g2 o=x s=b"},
			},
			{
				"a subquery in the clause, reading another graph",
				`SELECT * WHERE { GRAPH ?g { SELECT DISTINCT ?s WHERE { GRAPH ?h { ?s :knows [] } } } }`,
				{"g=g1 s=a", "g=g1 s=b", "g=g2 s=a", "g=g2 s=b", "g=g3 s=a", "g=g3 s=b"},
			},
			{
				"a graph named by IRI",
				`SELECT DISTINCT * WHERE { GRAPH :g2 { [] ?p [] } }`,
				{"p=knows", "p=likes"},
			},
		},
	)
}

@(test)
test_count_distinct_does_not_compare_blank_nodes :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{
				"beside COUNT(*), which counts them all",
				`SELECT (COUNT(DISTINCT *) AS ?n) (COUNT(*) AS ?m) WHERE { [] ?p [] }`,
				{"m=4 n=2"},
			},
			{
				"by group",
				`SELECT ?p (COUNT(DISTINCT *) AS ?n) WHERE { [] ?p ?o } GROUP BY ?p`,
				{"n=2 p=knows", "n=1 p=likes"},
			},
			{
				"in HAVING",
				`SELECT ?p WHERE { [] ?p ?o } GROUP BY ?p HAVING(COUNT(DISTINCT *) < 3)`,
				{"p=knows", "p=likes"},
			},
			{
				"over a sequence path",
				`SELECT (COUNT(DISTINCT *) AS ?n) WHERE { ?s :knows/^:knows ?o }`,
				{"n=4"},
			},
			{
				"in a subquery",
				`SELECT * WHERE { ?s :likes ?o { SELECT (COUNT(DISTINCT *) AS ?n) WHERE { [] ?p [] } } }`,
				{"n=2 o=a s=c"},
			},
			{
				"over every graph",
				`SELECT (COUNT(DISTINCT *) AS ?n) WHERE { GRAPH ?g { ?s :knows [] } }`,
				{"n=4"},
			},
			{
				"in a subquery, graph by graph",
				`SELECT * WHERE { GRAPH ?g { SELECT (COUNT(DISTINCT *) AS ?n) WHERE { ?s :knows [] } } }`,
				{"g=g1 n=2", "g=g2 n=2", "g=g3 n=0"},
			},
		},
	)
}

@(test)
test_without_distinct_every_match_counts :: proc(t: ^testing.T) {
	expect_cases(
		t,
		{
			{"anonymous", `SELECT * WHERE { [] ?p [] }`, {"p=knows", "p=knows", "p=knows", "p=likes"}},
			{"no variable at all", `SELECT * WHERE { [] :knows [] }`, {"", "", ""}},
			{"counted", `SELECT (COUNT(*) AS ?n) WHERE { [] ?p [] }`, {"n=4"}},
			{
				"a sequence",
				`SELECT * WHERE { ?s :knows/^:knows ?o }`,
				{"o=a s=a", "o=a s=a", "o=b s=a", "o=a s=b", "o=b s=b"},
			},
			{
				"a subquery",
				`SELECT * WHERE { { SELECT * WHERE { ?s :knows [] } } }`,
				{"s=a", "s=a", "s=b"},
			},
			{
				"GRAPH ?g",
				`SELECT * WHERE { GRAPH ?g { ?s :knows [] } }`,
				{"g=g1 s=a", "g=g1 s=a", "g=g1 s=b", "g=g2 s=a", "g=g2 s=b"},
			},
		},
	)
}

// The rule asked directly. `#1`, `#2` are blank nodes in one query and, in
// the other, variables that nothing else uses and the query leaves out of
// what it selects.
@(test)
test_blank_node_is_as_good_as_a_hidden_variable :: proc(t: ^testing.T) {
	Body :: struct {
		vars: string, // every variable of text
		text: string,
	}
	bodies := [?]Body {
		{`?p`, `#1 ?p #2`},
		{`?s ?p ?q`, `?s ?p #1 . #1 ?q #2`},
		{`?s ?q ?o`, `?s :knows #1 . #1 ?q ?o`},
		{`?s ?o`, `?s :knows #1 . ?o :knows #1`},
		{`?s ?o`, `#1 :knows ?s , ?o`},
		{`?i`, `#1 :list #2 . #2 rdf:rest*/rdf:first ?i`},
		{`?o`, `#1 :knows+ ?o`},
		{`?s ?o`, `?s ( :knows/^:knows ) ?o . ?o :knows #1`},
		{`?s ?q ?o`, `?s :knows #1 OPTIONAL { ?s ?q #2 . #2 :likes ?o }`},
		{`?s ?o`, `{ ?s :knows #1 } UNION { #2 :knows ?s } OPTIONAL { ?s :likes ?o }`},
		{`?s ?q`, `?s ?q #1 MINUS { ?s :likes #2 }`},
		{`?s ?q`, `?s ?q #1 FILTER EXISTS { ?s :knows #2 }`},
		{`?s ?x`, `?s :knows #1 BIND(:z AS ?x)`},
		{`?s ?o`, `?s :knows #1 { SELECT DISTINCT ?o WHERE { ?o ?q #2 } }`},
	}
	// Where the body goes: `!` is DISTINCT or nothing, `~` what is selected.
	places := [?][2]string {
		{`SELECT !~ WHERE { `, ` }`},
		{`SELECT !~ WHERE { GRAPH :g1 { `, ` } }`},
		{`SELECT * WHERE { { SELECT !~ WHERE { `, ` } } }`},
		{`SELECT * WHERE { ?u :likes ?v { SELECT !~ WHERE { `, ` } } }`},
		{`SELECT * WHERE { ?u :likes ?v OPTIONAL { SELECT !~ WHERE { `, ` } } }`},
		{`SELECT * WHERE { GRAPH ?g { SELECT !~ WHERE { `, ` } } }`},
		{`SELECT * WHERE { GRAPH ?g { ?u ?r ?v { SELECT !~ WHERE { `, ` } } } }`},
		{`SELECT * WHERE { GRAPH ?g { GRAPH ?h { SELECT !~ WHERE { `, ` } } } }`},
		{`SELECT * WHERE { GRAPH ?g { ?u ?r :b { SELECT !~ WHERE { GRAPH :g1 { `, ` } } } } }`},
	}
	// ask puts a query together and answers it.
	ask :: proc(
		t: ^testing.T,
		d: ^Test_DB,
		place: [2]string,
		body, modifier, selected, hidden: string,
	) -> (
		text: string,
		rows: [dynamic]string,
	) {
		text = strings.concatenate({place[0], body, place[1]}, context.temp_allocator)
		text, _ = strings.replace_all(text, "!", modifier, context.temp_allocator)
		text, _ = strings.replace_all(text, "~", selected, context.temp_allocator)
		text, _ = strings.replace_all(text, "#", hidden, context.temp_allocator)
		rows = solve(t, d, text)
		return
	}
	d: Test_DB
	defer test_db_close(&d)
	if !load(t, &d) {
		return
	}
	for place in places {
		for body in bodies {
			_, every := ask(t, &d, place, body.text, "", "*", "_:h")
			defer destroy_rows(&every)
			text, distinct_ := ask(t, &d, place, body.text, "DISTINCT ", "*", "_:h")
			defer destroy_rows(&distinct_)

			_, named := ask(t, &d, place, body.text, "", body.vars, "?h")
			defer destroy_rows(&named)
			testing.expectf(t, slice.equal(every[:], named[:]), "%s, without DISTINCT:\n got  %v\n want %v", text, every, named)
			_, named_distinct := ask(t, &d, place, body.text, "DISTINCT ", body.vars, "?h")
			defer destroy_rows(&named_distinct)
			testing.expectf(t, slice.equal(distinct_[:], named_distinct[:]), "%s:\n got  %v\n want %v", text, distinct_, named_distinct)

			// Nothing beside the subquery repeats in any of these places, so
			// a repeat in the whole answer is one in the subquery's.
			once := slice.unique(slice.clone(every[:], context.temp_allocator))
			testing.expectf(t, slice.equal(distinct_[:], once), "%s:\n got  %v\n want %v", text, distinct_, once)
			if place != places[0] {
				continue
			}
			_, counted := ask(t, &d, {`SELECT (COUNT(!*) AS ?n) WHERE { `, ` }`}, body.text, "DISTINCT ", "", "_:h")
			defer destroy_rows(&counted)
			want := fmt.tprintf("n=%d", len(once))
			testing.expectf(t, len(counted) == 1 && counted[0] == want, "%s, counted:\n got  %v\n want %s", text, counted, want)
		}
	}
}

// --- helpers --------------------------------------------------------

@(private = "file")
PREFIX :: `PREFIX : <http://example/>
PREFIX rdf: <http://www.w3.org/1999/02/22-rdf-syntax-ns#>
`

@(private = "file")
load :: proc(t: ^testing.T, d: ^Test_DB, loc := #caller_location) -> bool {
	return(
		test_db_open(t, d, "distinct", loc = loc) &&
		test_db_load(t, d, DATA, loc = loc) &&
		test_db_load(t, d, DATA, rdf.IRI("http://example/g1"), loc = loc) &&
		test_db_load(t, d, OTHER, rdf.IRI("http://example/g2"), loc = loc) &&
		test_db_load(t, d, SHAPES, rdf.IRI("http://example/g3"), loc = loc) \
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

// solve returns a query's solutions sorted, so that they can be compared as
// the multiset they are.
@(private = "file")
solve :: proc(t: ^testing.T, d: ^Test_DB, query: string, loc := #caller_location) -> [dynamic]string {
	text := strings.concatenate({PREFIX, query}, context.temp_allocator)
	rows, _ := test_solve(t, d, text, render_bindings, loc)
	slice.sort(rows[:])
	return rows
}

// render_bindings writes `o=b s=a`: every variable bound, in name order, an
// IRI without its namespace, a literal by its lexical form and anything else
// by its ID, so that two different terms never read the same.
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
		case:
			text = fmt.tprintf("#%d", id)
		}
		append(&parts, strings.concatenate({names[slot], "=", text}, context.temp_allocator))
	}
	slice.sort(parts[:])
	return strings.join(parts[:], " ")
}
