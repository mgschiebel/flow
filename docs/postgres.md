# Postgres-backed `Store`: feasibility (Blood 0.0.25)

*Investigated December 28, 2026 against the official packages fetched with `blood pkg add`, Blood
`0.0.25`. **Implemented in 0.5.0**: `store-sql/` is `flowdb`, the `Store` layer over `sql.Db`, and
it passes `flow.store.check_store` against in-memory SQLite. A live Postgres server has
not been exercised yet — that needs a database in local CI.*

## What ships in 0.0.25

| Package | What it is | Caps | FFI |
|---|---|---|---|
| `pg` | Pure-Blood PostgreSQL v3 wire-protocol client: `Conn.query/exec` with `[Param]`, `tx`, `savepoint`, `run_pipeline`, `copy_in/out`, `listen/notify`, `ServerError.is_unique/is_serialization_failure/is_deadlock`, `Bytea`, typed helpers | `.Clock .Fs .Net .Random`, deps `tls` + `tls.io` | none |
| `sql` | Typed DB interface over `service Db`: `exec`, `query_as`, `query_opt`, `scalar`, `scalar_opt`, `returning_*`, `@derive(sql.Row)`, `sql.Val`, batch, transactions, `migrate`, middleware (`QueryBudget`, `ReadOnly`, `SlowLog`) | `.Clock` | none |
| `sql.pg` | The `sql.Db` adapter for `pg`: `layer Open(PoolConfig): sql.Db, Pg`, `layer Pooled(Pool)`, bounded `Pool`, `PoolConfig.from_pg` | `.Clock .Fs .Net .Random` | none |
| `sql.sqlite` | The same `sql.Db` interface over `bsqlite` (embedded, single-node) | — | none |
| `bsqlite` | Pure-Blood SQLite 3 engine (`Database.exec/query_params/transaction`); no `sql.Db` layer of its own, `sql.sqlite` is the adapter | `.Clock .Fs .Stdio` | none |

So the portable route already exists: **`Store` over `sql`, with `sql.pg` (or `sql.sqlite`) as the
`Db` provider.** The adapter never sees a `pg` type; it needs only the `.Db` capability.

## Recommended shape

A separate package, not part of `flow`, and a `layer` rather than a trait impl (`docs/facade.md`
explains why a trait cannot carry `.Db`):

```
flow.store.sql      layer Pg: flow.store.Store needs { sql.Db }   caps: [.Db]
flow.store.sql      layer Sqlite: flow.store.Store needs { sql.Db }
                     the caller provides sql.pg.Open(...) || sql.sqlite.Open(...)   -- infrastructure
```

Why separate: adding `pg`/`sql.pg` to the core `flow` package would force `.Clock .Fs .Net .Random`
and the two `tls`/`tls.io` grants on every consumer, including wasm and in-memory users. The front
door stays dependency-free; the database lives behind the facade, exactly as the trust-boundary
decision in the refactor plan says.

Sketch, typechecked in a scratch package against `sql` 0.0.25 (no server needed):

```blood
pub fn get(tenant: str, name: str, max: u64) -> Option<Vec<u8>> needs { sql.Db } fails { sql.Error } {
    let params: Vec<sql.Val> = [
        sql.Val.Text(tenant.clone()),
        sql.Val.Text(name.clone()),
        sql.Val.Int(max.to_i64()),
    ]
    sql.scalar_opt<Vec<u8>>(
        "SELECT body FROM flow_records
          WHERE tenant = $1 AND name = $2 AND live AND octet_length(body) <= $3",
        params,
    )?
}
```

## Contract mapping

One table keeps the facade's semantics without any provider concept leaking:

```sql
CREATE TABLE flow_records (
    tenant   text    NOT NULL,
    name     text    NOT NULL,
    revision bigint  NOT NULL,
    live     boolean NOT NULL,
    body     bytea   NOT NULL DEFAULT '\x',
    actor    text    NOT NULL,
    at       bigint  NOT NULL,
    reason   text    NOT NULL,
    PRIMARY KEY (tenant, name)
);
```

- `put` with `Expect.Missing`: `INSERT … ON CONFLICT (tenant, name) DO NOTHING RETURNING revision`,
  so zero rows means `Conflict`.
- `put` with `Expect.Revision`: one `UPDATE … SET revision = revision + 1, body = $3, …
  WHERE tenant = $1 AND name = $2 AND live AND revision = $4 RETURNING revision`: the precondition
  and the write are the same statement, so it is atomic and race-free.
- `delete`: `UPDATE … SET live = false, revision = revision + 1 … WHERE … revision = $n
  RETURNING revision`, which keeps revisions monotonic across delete (the tombstone is the row) and
  fails `NotFound` when no live row matches.
- `get`: `SELECT body … WHERE tenant = $1 AND name = $2 AND live AND octet_length(body) <= $3`
  (the length check is what makes `TooLarge` a refusal instead of a truncation).
- `list`: `SELECT name, revision, octet_length(body) FROM flow_records WHERE tenant = $1 AND name
  LIKE $2 || '%' AND live ORDER BY name LIMIT $3`, with `$2` escaped for `%`/`_` using
  `pg.quote_literal`-style escaping, or better: `name >= $2 AND name < $2_upper` on a
  `WHERE` range so no wildcard escaping is needed.
- Errors: `sql.Error.UniqueViolation` → `Conflict`, `.Connection/.Busy/.Timeout` → `Unavailable`,
  `.Syntax/.Decode/.Usage` → `Malformed`, `.NotFound` → `NotFound`, everything else → `Internal`.
  `sql.Error` and any `pg.Error` are both caught inside the adapter.

`flow.store.check_store` becomes the acceptance test, run against a real server in local CI, and its
findings are what `attest` seals.

## What the investigation ruled out

- **`pg` alone, without `sql`**: works (see the probe below) but couples the adapter to `pg`'s
  `QueryResult` row shape and loses the `sqlite` sibling for embedded single-node use. Only worth it
  if `sql`'s `Db` indirection ever gets in the way of batching a CAS with its audit write.
- **Storing records as JSON in one column per tenant**: loses the revision CAS in a single statement
  and the prefix-ordering of `list`; rejected.
- **Awaiting an official provider that also implements `Store`**: none exists; `pg`/`sql.pg` are
  transport and SQL layers, so the small adapter is ours to write.

## Traps found while typechecking

- `sql.Val` has no constructors: build variants directly (`sql.Val.Text`, `.Int`, `.Bytes`,
  `.Null`). Non-UTF-8 bodies go in `.Bytes`; `Val` is UTF-8 text otherwise.
- `sql.scalar_opt<Vec<u8>>` is the bytea read path; `octet_length` keeps reads bounded server-side.
- Reading through raw `pg` instead returns `Vec<Vec<Option<Vec<u8>>>>` in text format: cells are
  borrowed views that must be `.clone()`d to keep, and `revision` must be parsed
  (`parse_u64` adds `std.Malformed`/`std.Overflow` to the failure set).
- `pg.Conn` is `linear`, so a direct adapter struct must expose an explicit `close`; `Store` has no
  lifecycle operation. The `sql.pg.Pool` route avoids this: the pool owns and recycles connections.
- `pg`/`sql.pg` depend on `tls`/`tls.io` and inherit unaudited SCRAM-SHA-256 (crypto) even without
  TLS. Per the refactor plan that keeps public hosting behind Blood's TLS gate; staging only.
- The `sql.pg` layer brings `pool` (bounded connections), prepared-statement caching and the `Pg`
  peer service, so worker pods can share one pool per process without new code in `flow`.

## Probe

Two scratch packages were used, and both pass `blood check`:

- `/tmp/opencode/pgprobe` — deps `pg`, `sql`, `bsqlite`, `sql.pg`; direct `pg.Conn` CAS insert and
  bounded read; confirms the caps/grants wiring (`pg` needs
  `caps: [.Clock, .Fs, .Net, .Random]` plus `Grant { via: ["pg", "tls"], caps: [.Fs] }` and
  `Grant { via: ["pg", "tls.io"], caps: [.Fs, .Net] }`).
- `/tmp/opencode/sqlprobe` — dep `sql` only; `Store`-shaped `put`/`get` over `sql.scalar_opt` and
  `sql.exec` with `needs { sql.Db }` and `fails { sql.Error }`. This is the shape to implement.

## What shipped

`store-sql/` is a separate package (`flowdb`, pinned to the released core tag) with:

1. `POSTGRES_SCHEMA` / `SQLITE_SCHEMA` + `schema()` and `create_schema()`, chosen by `sql.Db.dialect()`,
2. `layer Records: flow.store.Store needs { sql.Db }` implementing all four operations; no `pg` or
   `sql` type appears in any public signature,
3. `check_store` green against `sql.sqlite.Memory` in `store-sql/tests.blood` (local CI), plus direct
   revision/delete assertions,
4. dialect notes learned the hard way: `sql` binds placeholders positionally on SQLite, so `$1..$n`
   must ascend through the statement text — that is why every update sets before it filters.

Live Postgres (v0.5.1): `store-sql/pg/` is a `pgconformance` binary and `store-sql/ci/pg-conformance.sh`
starts `postgres:17-alpine` and runs the whole contract plus an enqueue → claim → complete flow
through a `sql.pg` pool. The first live run found one SQL portability bug the SQLite suite could not:

- `substr(name, 1, $2)` with `$2` bound as `sql.Val.Int` becomes `substr(text, bigint, bigint)` in
  PostgreSQL, which does not resolve and surfaces as `sql.Error.Usage` (server error class mapped to
  Usage) — `flow.engine.claim_next` failed on the timer/list path because of it. The portable form
  binds the prefix twice: `substr(name, 1, length($2)) = $3`. Anything that passes a number into a
  text function must go through `length(...)`, not a bound integer.

Still to do: decide whether the adapter gets its own repository once it has consumers.
