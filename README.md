# flow

Durable runs with human-in-the-loop pauses, fan-out/joins, retries, leases, scheduling and audit
trails for scalable workers; backed by a storage facade.

Status: pre-alpha scaffold, part of the pure-Blood Skaldsaga ecosystem. See the Skaldsaga handoff
for the refactor plan. Pure Blood, no dependencies yet, toolchain `0.0.25`.

## What is here

| File | Owns |
|---|---|
| `store.blood` | The storage facade: `Key`, `Audit`, `Expect`, `Entry`, `Summary`, `Error`, the `Store` trait and the key/tenant grammar. |
| `store_mem.blood` | `layer Memory`: the in-memory backend and reference implementation. |
| `store_check.blood` | `check_store`: the conformance suite every backend must pass. |
| `run.blood` | The run/step state machine (`State`, `Event`, `State.apply`), terminals, and the fan-out join (`Join`, `join_outcome`). |
| `record.blood` | JSON record codec; bad bytes or bad JSON fail `Malformed`, never a JSON error. |
| `lease.blood` | Worker leases: `claim`, `renew`, `release`, fencing `epoch`, expiry. |
| `idem.blood` | Idempotency keys for step effects: `begin`, `finish`. |
| `retry.blood` | Deterministic backoff `Policy`, `not_before`, `due`. |
| `timer.blood` | Time-ordered timers: `arm`, `due`, `take`, `cancel`. |
| `audit.blood` | Append-only audit trail: `append`, `trail`, unique caller-assigned sequences. |
| `engine.blood` | Composition: `enqueue`, `claim_next`, `heartbeat`, `complete`/`failed`/`retry`/`suspend`/`resume`/`cancel`, `run_worker`, `progress`, `read_step`. |
| `docs/postgres.md` | Feasibility of a Postgres/SQL backend behind the facade (investigated, not implemented). |
| `store-sql/` | `flowdb`: the `Store` layer over `sql.Db` (Postgres via `sql.pg`, embedded via `sql.sqlite`). Own package: `cd store-sql && blood test`. |
| `docs/facade.md` | Why `Store` is a service + layers (decided and implemented in 0.5.0). |

Everything above sits on `Store` alone: no facade change was needed for leases, retries, timers,
idempotency or the trail. All time is passed in by the caller (`now`, `at`, `Audit.at`), never read
from a clock, so every decision replays.

## The storage contract (frozen for 0.1.x)

Callers reach durable state only through `flow.store.Store`, a **service**: a backend is a `layer`
provided at the program root. (Blood traits are strictly pure, so a capability-bearing backend could
never implement a trait — see `docs/facade.md`.) A backend maps keys to its own layout and never
leaks provider details; swapping memory for an embedded database or PostgreSQL cannot change caller
code.

```blood
// application root: one layer for the process
let cells: std.sync.Shared<std.sync.Mutex<flow.store.MemState>> = std.sync.Shared.new_mutex(flow.store.MemState.new())
defer { std.sync.Shared.release_mutex(move cells) }
provide { flow.store.Memory(cells) } {
    flow.engine.run_worker("tenant-1", "w1", now, ttl, 10, handler)?
}
```

Every store-touching function declares `needs { flow.store.Store }`; the core package itself needs no
host access at all (`caps: []`).

- **Logical keys only.** A `Key` is `(tenant, name)`; `name` is `/`-separated segments of
  `A-Z a-z 0-9 . _ -`, at most 128 bytes per segment and 512 bytes per name. `.` and `..` segments
  are refused, so a path-mapping backend stays traversal safe.
- **Tenants are isolated.** Every `Key` carries its tenant and `list` never crosses tenants.
- **Bounded reads.** `get(key, max_bytes)` fails `TooLarge` when the body is longer than the bound.
  It never truncates. `max_bytes` is inclusive.
- **Atomic writes with audit.** `put(key, bytes, audit, expect, max_bytes)` writes the body and its
  `Audit { actor, at, reason }` completely or not at all. The facade reads no clock: the caller
  supplies `at`, so replays are deterministic.
- **Compare-and-set.** `Expect` is `Any`, `Missing` (no live record) or `Revision { rev }`. The
  precondition is checked in the same atomic step as the write, so two workers claiming one step
  cannot both win. A failed precondition fails `Conflict { expected, actual }` and changes nothing.
- **Monotonic revisions.** Revisions start at 1 and only grow per key, including across delete.
  Revision 0 means "no live record". `delete` requires the same `Expect` and returns the delete's
  revision; the revision of a delete is never reused.
- **Bounded lists.** `list(tenant, prefix, limit)` returns live `Summary { name, revision, len }`,
  sorted by full key name, at most `limit`. `limit` 0 returns nothing.
- **Normalized errors.** `Error` is the only failure surface: `NotFound`, `Conflict`, `TooLarge`,
  `Malformed`, `Denied`, `Unavailable`, `Internal`. Malformed keys fail before any I/O.

## Conformance

Any backend proves itself with the same suite; the suite returns findings instead of failing, so one
run reports every violation:

```blood
let fails: Vec<flow.store.Failure> = flow.store.check_store(mut my_backend)
assert fails.len() == 0
```

`flow.store.Mem` is the reference backend and passes it; `store_check_tests.blood` keeps a
deliberately lax backend that must fail, so the suite is itself tested. The findings are meant to
feed `attest` evidence, not to be reformatted.

## The run/step machine

A run and each step share one `State`; the engine drives steps and a run's state is the join of its
steps (`join_outcome`). The machine is pure (no clock, store or randomness), so it replays.

`Pending → Running{1}` on `Start`; `Running{n}` can `Suspend` to `WaitingHuman{n}` (a human answer
`Resume`s the same attempt), `Succeed` to `Completed`, `Fail` to `Failed`, `Retry{attempt n+1}`,
or `Cancel`. `Retry` resumes with `Due` (the engine only sends it once `not_before` has passed).
Terminal states (`Completed`, `Failed`, `Cancelled`) accept nothing: a finished run is immutable and
the audit trail records it. An illegal event fails `Illegal { from, event }` rather than being
silently ignored.

Fan-out: `join_outcome(.All | .Any | .FailFast, children)` returns `Pending`, `Completed` or
`Failed`. `All` requires every child to complete and treats a cancelled child as a failure;
`Any` completes on the first completed child; `FailFast` fails on a failed child but lets cancelled
siblings go. An empty fan-out completes for `All`/`FailFast` and fails for `Any`.

## Leases, retries, timers, idempotency, audit (0.2.x)

All built on `Store` compare-and-set; each operation is one atomic write, and a lost race is a
normal answer rather than an exception.

- **Leases** (`flow.lease`): one record per resource, its store revision is the CAS token, `epoch`
  only grows and is the fencing token. `claim` takes a missing or expired lease and fails a live one
  as `Busy`; stealing an expired lease bumps the epoch. Expiry is inclusive
  (`expires_at <= now`). `renew` and `release` are pure CAS on the revision: `None`/`false` means
  the lease is no longer ours (stolen, released or overwritten). A late renew cannot resurrect a
  lease that was taken over, but it does keep one that merely grew stale with nobody else claiming
  it. `ttl` 0 is refused.
- **Idempotency** (`flow.idem`): one record per effect, created only with `Expect.Missing`, so
  exactly one worker sees `Began`; a later caller sees `Busy { owner, at }` or `Done`. `finish`
  marks it done and is CAS on the revision. The record does not store results: the step record does.
  The key is `idem/<run>/<step>/<name>` via `Idem.key`.
- **Retries** (`flow.retry`): `Policy { base_ms, factor, max_ms }` (default 1s doubling to 60s),
  saturating, no jitter (the engine may add seeded jitter before writing `not_before`, so replay
  stays exact). `not_before(failed_attempt, now)` and `due(state, now)`; only `Retry` states have a
  timer.
- **Timers** (`flow.timer`): keys are `timers/<20-digit at>/<id>`, so `list` comes back in fire
  order and `due(tenant, now, limit)` reads only bodies it may fire and stops at the first future
  timer. `take` fires exactly once (CAS delete); a second taker gets `false`. Arming the same id at
  the same time twice returns `None`; a different time is a separate timer (arm the new one, cancel
  the old key). Payload is opaque.
- **Audit trail** (`flow.audit`): append-only events keyed `audit/<run>/<20-digit seq>`, so a trail
  reads back in order. Sequences are caller-assigned and unique per run; a duplicate fails
  `Conflict`, which is how a double transition shows up. `Event { seq, at, actor, kind, detail }` is
  what `attest` can seal; the store's own `Audit` metadata stays as the last-writer record.

## Engine (0.3.x)

`flow.engine` composes the layer into durable step lifecycle, with the audit event written by the
engine rather than the caller. Keys inside one tenant: `runs/<run>`, `steps/<run>/<step>`,
`leases/<run>/<step>`, `timers/<at>/<run>/<step>`, `audit/<run>/<seq>`.

- **Readiness is the timer list.** `enqueue`, `resume` and `retry` arm a timer at the moment the step
  becomes claimable. `claim_next` consumes a due timer, takes the lease, moves the step to `Running`
  and arms a timer at the lease expiry. A worker that dies is therefore found again with no extra
  reaper, and a due timer that finds a live lease re-arms at the new expiry.
- **One atomic write moves a step.** `Claimed { state, revision, held }` is the token; `complete`,
  `failed`, `retry` and `suspend` compare-and-set the step record against it. A stale token (expired
  lease, takeover, someone else moved the step) is answered `false` and changes nothing.
- **Takeover keeps the attempt.** A `Running` step whose lease expired is reclaimed as the same
  attempt with a bumped revision, so the old worker's token is fenced out. `retry` bumps the attempt
  and stores `not_before` from the backoff policy.
- **Human waits cost nothing.** `suspend` parks the step in `WaitingHuman` and arms no timer;
  `resume` puts it back in `Running` and arms one at `now`. Resuming a step that is not waiting is
  refused.
- **`run_worker`** is one replayable pass: it claims due steps until `max_steps` or until nothing is
  claimable, applies a `Verdict` from the handler (`Complete`, `Fail`, `Retry`, `Suspend`), and
  returns how many were handled. `now` is fixed for the pass, so a retry it schedules is due only on
  a later pass with a later clock. Each claim is guarded by an idempotency record keyed
  `(run, step, lease epoch)`: a duplicate delivery of the same claim finds `Done` and finishes the
  step without running the handler again, and a retry or takeover gets a fresh key because it is a
  new claim.
- **Run state is derived, never stored.** `progress(tenant, run, join, limit)` aggregates the steps
  into `Progress { state, outcome, counts, truncated }`: `RunState` is `Empty`, `Pending`, `Running`,
  `WaitingHuman`, `Completed`, `Failed` or `Cancelled`, and `outcome` is the `join_outcome` policy
  result. It reads at most `limit` step records and sets `truncated` when the run has more. `cancel`
  moves any unfinished step to `Cancelled` and fences out a worker holding it.
- **Crash ordering.** Timers are armed *before* the transition they announce, and the lease is
  released only after the transition wins, so a crash cannot lose a step. The audit event is
  appended after the transition: a crash between the two leaves a skipped sequence in the trail,
  never an event for a transition that did not happen. The step record's own store audit metadata
  still names the actor, time and reason, so reconciliation can re-append.

## A real database

`store-sql/` is `flowdb`: the same `Store` service over `sql.Db`, with no provider type in any
signature. Provide a `Db` and the layer together:

```blood
provide { sql.pg.Open(sql.pg.PoolConfig.from_pg(pg.Config.from_url(url)?)), flowdb.Records } {
    flowdb.create_schema()?                  // one table, dialect-aware DDL
    flow.engine.run_worker("tenant-1", "w1", now, ttl, 10, handler)?
}
```

`sql.sqlite.Open(path, options)` (or `sql.sqlite.Memory`) swaps the provider without touching the
engine. The adapter passes `flow.store.check_store` in `store-sql/tests.blood` against in-memory
SQLite, and `store-sql/pg/` runs the same contract plus an enqueue/claim/complete flow on a real
Postgres:

```sh
cd store-sql && sh ci/pg-conformance.sh     # starts postgres:17-alpine in podman or docker
```

Design notes and the Postgres mapping: `docs/postgres.md`.

## Consumer example

`examples/worker/` is a package that depends only on the **published** artifacts
(`flow@v0.5.0` and `flowdb@v0.5.0` from `store-sql`) and shows the shape Skaldsaga uses:

```blood
provide { std.sys.Host, sql.sqlite.Memory, flowdb.Records } {   // or sql.pg.Open(...) for Postgres
    flowdb.create_schema()?
    flow.engine.enqueue("acme", flow.engine.Target { run: "run-1", step: "draft" }, "api", now)?
    flow.engine.run_worker("acme", "worker-1", now, 30_000, 10, handler)?    // handler is pure
    flow.engine.progress("acme", "run-1", .All, 10)?                       // derived run state
    flow.audit.trail("acme", "run-1", 20)?                                 // the run's history
}
```

It also proves the tag is consumable: `cd examples/worker && blood pkg lock && blood test` fetches
both packages from GitHub and runs a complete enqueue → work → human wait → resume → complete flow.

## Develop

```sh
blood check          # core
blood test
blood lint

cd store-sql && blood pkg lock && blood test         # SQL adapter (pins the core tag)
cd examples/worker && blood pkg lock && blood test  # consumer of the published tag
```

License: MIT (see LICENSE).
