# Facade capabilities: `Store` must become a service (proposed)

*Proposed December 28, 2026, Blood `0.0.25`. This is a **contract change request**; nothing below is
implemented. Everything was verified in scratch packages (`/tmp/opencode/{effprobe,sqlprobe}`) and
in the repo's own tests.*

## The blocker

A Postgres (or filesystem, or SQLite) backend cannot implement `flow.store.Store`, because Blood
traits are strictly pure:

```
[load] rejected old_syntax: impl method `f` cannot declare `needs`; traits are strictly pure —
use a `service` and `layer` for capability-bearing operations
```

Every real backend needs a capability (`sql.Db` for `sql`/`sql.pg`, `std.sys.Fs` for a filesystem or
`bsqlite` backend). Trait impls may not declare `needs`, so the only implementations the frozen
0.1.x facade admits are **pure** ones — `flow.store.Mem` is the only backend that can ever exist
behind it. That blocks the plan's filesystem, embedded and Postgres backends, and it cannot be
worked around from the adapter side (services are lexical effects, so a backend cannot smuggle a
connection through a value either).

`flow.store.check_store` has the same limit: it is generic over `B: Store` and calls the trait, so
it can only ever run against pure backends.

## Proposed fix: `Store` becomes a service, backends become layers

Blood's own database package does exactly this (`sql` ships `pub service Db`, `sql.pg` ships
`layer Open(...): Db`), so this is the idiomatic shape rather than an invention.

```blood
// store.blood (0.5.0)
pub service Store {
    fn get(key: Key, max_bytes: u64) -> Option<Entry> fails { Error };
    fn put(key: Key, move bytes: Vec<u8>, audit: Audit, expect: Expect, max_bytes: u64) -> u64 fails { Error };
    fn delete(key: Key, expect: Expect, audit: Audit) -> u64 fails { Error };
    fn list(tenant: str, prefix: str, limit: u64) -> Vec<Summary> fails { Error };
}
```

The contract text does not change: bounded reads, atomic writes with audit, compare-and-set,
monotonic revisions, tenant isolation, normalized errors all stay exactly as accepted. Only *how a
backend is plugged in* changes.

Backends:

```blood
// store_mem.blood
pub layer Memory(cells: view std.sync.Shared<std.sync.Mutex<MemState>>): Store

// a future store-sql package (see docs/postgres.md)
pub layer Pg: Store needs { sql.Db }
pub layer Sqlite: Store needs { sql.Db }
```

Callers: every function that touches the store gains `needs { flow.store.Store }` and drops its
`B: Store` type parameter. The app root provides one layer for its lifetime:

```blood
provide { flow.store.sql.Pg(pool) } {
    flow.engine.run_worker(tenant, worker, now, ttl, 10, handler)?
}
```

Tests provide the memory layer. Verified shape (this compiles and passes):

```blood
let cells: std.sync.Shared<std.sync.Mutex<MemState>> = std.sync.Shared.new_mutex(MemState.new())
defer { std.sync.Shared.release_mutex(move cells) }
provide { flow.store.Memory(cells) } {
    assert flow.store.check_store()?.len() == 0
}
```

The `defer` is needed because `Shared` is linear and `?` inside the scope can exit early; it runs on
structured exits, which was verified with a failing `?` path.

## What was verified

| Shape | Result |
|---|---|
| `service` facade + `layer` provider + `provide { Layer }` in a test | compiles, passes |
| Stateful memory layer via `view Shared<Mutex<Map<...>>>` | compiles, passes across calls |
| `defer { Shared.release_mutex(move cells) }` with `?` inside the scope | compiles, no linear leak |
| `layer Pg: Store needs { sql.Db }` calling `sql.scalar_opt`/`sql.exec` | compiles (sqlprobe) |
| Trait impl adding `needs` | refused by the compiler (the blocker) |
| Closure-typed test helper that provides the layer | refused: the closure needs the service at its definition site, so each test must `provide` itself |

## Impact

Mechanical but wide, and breaking:

- `store.blood`: trait → service (4 signatures lose `Self`).
- `store_mem.blood`: `Mem` struct → `MemState` + `Memory` layer.
- `store_check.blood`: `check_store<B: Store>(mut s: B)` → `check_store() needs { Store }`; the
  deliberately lax backend in `store_check_tests.blood` becomes a layer too.
- `lease`, `idem`, `timer`, `audit`, `engine`: drop the type parameter and `mut s` plumbing, add
  `needs { flow.store.Store }` (≈40 functions).
- Tests: 67 tests get two setup lines and a `provide` scope; assertions stay.
- Consumers (`skaldsaga.core`, `skaldsaga.mcp`, `skaldsaga.web`): store-touching functions gain
  `needs { flow.store.Store }`; their roots provide a layer. Any consumer that only wants in-memory
  or filesystem storage provides `Memory` (or a future `Files` layer) and changes nothing else.
- `run_worker`'s handler stays `Claimed -> Verdict` (pure). That is fine for the convenience loop,
  but a real worker that writes story records or calls OpenRouter has its own capabilities and will
  drive `claim_next`/`complete` directly. Worth deciding now whether `run_worker` should be kept at
  all, or replaced by a documented loop pattern.

Not affected: `run.blood` (machine), `retry.blood` (pure math), `record.blood` (codec), and the
`Error`/`Key`/`Audit`/`Expect`/`Entry`/`Summary` types. The conformance suite's checks, the
idempotency/timer/audit semantics and every ordering guarantee stay as they are.

## Alternatives considered

- **Keep the trait, add a parallel service and let the engine use the service.** Two facades with the
  same semantics drift, and the conformance suite would have to be duplicated. Rejected.
- **Backend-specific service API next to the trait, engine grows a second implementation.** Doubles
  the engine and the tests. Rejected.
- **Keep everything pure and make backends non-Blood** (the plan's trust-boundary escape hatch: "a
  backing service behind the facade need not be Blood"). Possible but worse: it gives up pure-Blood
  storage, and the adapter would still be a service layer in our code, so the complexity does not
  go away.

## Decision needed

1. Approve converting `Store` (and the `check_store` suite) to a service + layers, released as
   **0.5.0** (breaking; no consumer has shipped yet).
2. Approve the memory backend keeping a `Shared<Mutex<MemState>>` (a `defer` in each scope), or ask
   for a different memory story (for example a `provide`-scoped session value).

Once approved I can do the conversion, keep all 67 tests green (they move to `provide` scopes), and
then build the SQL/Postgres layer on top, with `check_store` running against `sql.sqlite` in local CI
and against a real Postgres when one is available.
