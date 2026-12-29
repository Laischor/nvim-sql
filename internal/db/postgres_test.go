package db

import (
	"context"
	"encoding/json"
	"net/url"
	"os"
	"strconv"
	"testing"

	"github.com/Laischor/nvim-sql/internal/config"
)

// pgServer builds a config.Server from $SQLEDIT_TEST_PG (postgres://user:pass@host:port/db); skips when unset.
func pgServer(t *testing.T) *config.Server {
	t.Helper()
	dsn := os.Getenv("SQLEDIT_TEST_PG")
	if dsn == "" {
		t.Skip("SQLEDIT_TEST_PG not set (e.g. postgres://user:pass@localhost:5432/db)")
	}
	u, err := url.Parse(dsn)
	if err != nil {
		t.Fatal(err)
	}
	port := 5432
	if p := u.Port(); p != "" {
		port, _ = strconv.Atoi(p)
	}
	pass, _ := u.User.Password()
	return &config.Server{
		Name:     "pgtest",
		Adapter:  "postgres",
		Host:     u.Hostname(),
		Port:     port,
		User:     u.User.Username(),
		Password: pass,
		Database: u.Path[1:],
		SSLMode:  "disable",
	}
}

func TestPGEndToEnd(t *testing.T) {
	srv := pgServer(t)
	ctx := context.Background()

	dbs, err := PGListDatabases(ctx, srv)
	if err != nil {
		t.Fatal(err)
	}
	if len(dbs) == 0 {
		t.Fatal("no databases listed")
	}

	conn, err := PGConnect(ctx, srv, srv.Database)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	mustExec := func(sql string) {
		t.Helper()
		if _, err := conn.Query(ctx, sql, nil, 10); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	mustExec("DROP SCHEMA IF EXISTS sqledit_t CASCADE")
	mustExec("CREATE SCHEMA sqledit_t")
	t.Cleanup(func() { conn.Query(ctx, "DROP SCHEMA sqledit_t CASCADE", nil, 10) })
	mustExec("CREATE TABLE sqledit_t.owners (id serial PRIMARY KEY, name text NOT NULL)")
	mustExec(`CREATE TABLE sqledit_t.dogs (id serial PRIMARY KEY, name text,
	          owner_id int REFERENCES sqledit_t.owners(id))`)
	mustExec("INSERT INTO sqledit_t.owners (name) VALUES ('anna'), ('ben')")
	mustExec("INSERT INTO sqledit_t.dogs (name, owner_id) VALUES ('waldi', 1), ('strolch', NULL)")

	// query with text params + NULL handling
	res, err := conn.Query(ctx,
		"SELECT id, name, owner_id FROM sqledit_t.dogs WHERE name = $1", []any{"waldi"}, 10)
	if err != nil {
		t.Fatal(err)
	}
	if res.RowCount != 1 || res.Rows[0][1] != "waldi" {
		t.Fatalf("param select: %+v", res.Rows)
	}
	res, err = conn.Query(ctx, "SELECT owner_id FROM sqledit_t.dogs ORDER BY id", nil, 10)
	if err != nil {
		t.Fatal(err)
	}
	if res.Rows[1][0] != nil {
		t.Fatalf("NULL not preserved: %v", res.Rows[1][0])
	}

	// parameterized update (the edit grid path)
	res, err = conn.Query(ctx,
		"UPDATE sqledit_t.dogs SET name = $1 WHERE id = $2", []any{"bello", "1"}, 10)
	if err != nil {
		t.Fatal(err)
	}
	if res.RowsAffected != 1 {
		t.Fatalf("update: rows_affected = %d", res.RowsAffected)
	}

	objs, err := conn.Objects(ctx)
	if err != nil {
		t.Fatal(err)
	}
	found := false
	for _, o := range objs {
		if o.Schema == "sqledit_t" && o.Name == "dogs" && o.Type == "table" {
			found = true
		}
	}
	if !found {
		t.Fatalf("dogs not in objects: %+v", objs)
	}

	// the regression: Columns must survive the FK struct field
	cols, err := conn.Columns(ctx, "sqledit_t", "dogs")
	if err != nil {
		t.Fatalf("Columns: %v", err)
	}
	if len(cols) != 3 {
		t.Fatalf("columns: %+v", cols)
	}
	if !cols[0].PK || cols[0].Name != "id" {
		t.Fatalf("pk: %+v", cols[0])
	}
	fk := cols[2].FK
	if fk == nil || fk.Schema != "sqledit_t" || fk.Table != "owners" || fk.Column != "id" {
		t.Fatalf("fk: %+v", fk)
	}
	if cols[0].FK != nil || cols[1].FK != nil {
		t.Fatalf("unexpected fk: %+v", cols)
	}

	// result columns name their table by oid, whatever the search_path
	ownersOID := uint32(0)
	for _, o := range objs {
		if o.Schema == "sqledit_t" && o.Name == "owners" {
			ownersOID = o.OID
		}
	}
	sr, err := conn.Script(ctx, "SET search_path = sqledit_t; SELECT id, 1 AS x FROM owners; RESET search_path", 10)
	if err != nil || sr.Failed != nil {
		t.Fatalf("search_path script: %v %+v", err, sr)
	}
	if c := sr.Results[1].Columns; ownersOID == 0 || c[0].TableOID != ownersOID || c[1].TableOID != 0 {
		t.Fatalf("table oid: want %d, got %+v", ownersOID, c)
	}

	// same text, new table: the oid must not come from a statement cache
	sr, err = conn.Script(ctx, `CREATE TABLE sqledit_t.again (id int); SELECT * FROM sqledit_t.again;
		DROP TABLE sqledit_t.again; CREATE TABLE sqledit_t.again (id int); SELECT * FROM sqledit_t.again`, 10)
	if err != nil || sr.Failed != nil {
		t.Fatalf("recreate script: %v %+v", err, sr)
	}
	if a, b := sr.Results[1].Columns[0].TableOID, sr.Results[4].Columns[0].TableOID; a == 0 || a == b {
		t.Fatalf("stale table oid: %d, %d", a, b)
	}

	// numbers a float64 cannot hold survive, in plain and json columns
	res, err = conn.Query(ctx, `SELECT 9007199254740993::int8, 5::int8,
		'{"n": 9007199254740993}'::jsonb, '{"n": 5}'::jsonb, '{"n": 9007199254740993}'::json, NULL::jsonb`, nil, 10)
	if err != nil {
		t.Fatal(err)
	}
	got, _ := json.Marshal(res.Rows[0])
	want := `["9007199254740993",5,"{\"n\": 9007199254740993}",{"n":5},"{\"n\": 9007199254740993}",null]`
	if string(got) != want {
		t.Fatalf("big numbers:\n got %s\nwant %s", got, want)
	}

	// NaN and ±Infinity: readable, encodable, and accepted back as text params
	res, err = conn.Query(ctx, `SELECT 'NaN'::float8, 'Infinity'::float8, '-Infinity'::float4, 1.5::float8,
		'NaN'::numeric, '{NaN,1}'::float8[], $1::float8 = 'NaN', $2::float8 = '-Infinity'`, []any{"NaN", "-Infinity"}, 10)
	if err != nil {
		t.Fatal(err)
	}
	got, err = json.Marshal(res.Rows[0])
	if want := `["NaN","Infinity","-Infinity",1.5,"NaN","[NaN 1]",true,true]`; err != nil || string(got) != want {
		t.Fatalf("non-finite floats: %v\n got %s\nwant %s", err, got, want)
	}

	name := func() string {
		t.Helper()
		r, err := conn.Query(ctx, "SELECT name FROM sqledit_t.dogs WHERE id = 1", nil, 10)
		if err != nil {
			t.Fatal(err)
		}
		return r.Rows[0][0].(string)
	}

	// script: several statements, last one a SELECT
	sr, err = conn.Script(ctx, `
		UPDATE sqledit_t.dogs SET name = 'rex' WHERE id = 1;
		SELECT name FROM sqledit_t.dogs WHERE id = 1; -- check`, 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(sr.Results) != 2 || sr.Failed != nil || sr.Results[0].RowsAffected != 1 || sr.Results[1].Rows[0][0] != "rex" {
		t.Fatalf("script: %+v", sr)
	}
	if conn.InTx() {
		t.Fatal("script without BEGIN left a transaction open")
	}

	// begin / rollback keeps the session across calls
	if err := conn.Begin(ctx); err != nil {
		t.Fatal(err)
	}
	if err := conn.Begin(ctx); err != ErrInTx {
		t.Fatalf("second begin: %v", err)
	}
	if _, err := conn.Query(ctx, "UPDATE sqledit_t.dogs SET name = 'tx' WHERE id = 1", nil, 10); err != nil {
		t.Fatal(err)
	}
	if !conn.InTx() || name() != "tx" {
		t.Fatalf("in tx: %v %q", conn.InTx(), name())
	}
	if err := conn.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	if conn.InTx() || name() != "rex" {
		t.Fatalf("after rollback: %v %q", conn.InTx(), name())
	}
	if err := conn.Commit(ctx); err != ErrNoTx {
		t.Fatalf("commit without tx: %v", err)
	}

	// failed statement aborts the pg transaction: commit reports the rollback
	if err := conn.Begin(ctx); err != nil {
		t.Fatal(err)
	}
	conn.Query(ctx, "UPDATE sqledit_t.dogs SET name = 'lost' WHERE id = 1", nil, 10)
	if _, err := conn.Query(ctx, "SELECT * FROM sqledit_t.nope", nil, 10); err == nil {
		t.Fatal("expected error")
	}
	err = conn.Commit(ctx)
	if _, ok := err.(TxWarning); !ok {
		t.Fatalf("commit after abort: %v", err)
	}
	if conn.InTx() || name() != "rex" {
		t.Fatalf("after aborted commit: %v %q", conn.InTx(), name())
	}

	// BEGIN inside a script pins the session; batch inside uses a savepoint
	sr, err = conn.Script(ctx, "BEGIN; UPDATE sqledit_t.dogs SET name = 'script' WHERE id = 1", 10)
	if err != nil || sr.Failed != nil || !conn.InTx() {
		t.Fatalf("script begin: %v %+v", err, sr)
	}
	if _, err := conn.Batch(ctx, []Statement{
		{SQL: "UPDATE sqledit_t.dogs SET name = $1 WHERE id = $2", Params: []any{"x", "1"}},
		{SQL: "UPDATE sqledit_t.nope SET x = 1"},
	}); err == nil {
		t.Fatal("batch: expected error")
	}
	if name() != "script" {
		t.Fatalf("savepoint rollback: %q", name())
	}
	if err := conn.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if conn.InTx() || name() != "script" {
		t.Fatalf("after commit: %v %q", conn.InTx(), name())
	}
}
