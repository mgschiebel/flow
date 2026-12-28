# Agent instructions

This is a Blood package (`package.blood` + `.blood` files) at toolchain `0.0.25`.

```sh
blood check
blood test
blood lint
```

Rules:

- Pure Blood only. No FFI, no hand-written non-Blood code. Dependencies only official Blood packages
  or our own pure-Blood repos, added with `blood pkg add` so `package.lock` pins them.
- MIT. Keep `LICENSE` and the ported-source notices intact.
- `store.blood` (the facade contract) and `run.blood` (the state machine) are the frozen contract
  for 0.5.x: change them only with the coordinator, and bump the version when you do.
- `Store` is a **service**, backends are **layers**. Never turn it back into a trait and never make a
  backend carry a capability through a value: Blood traits are strictly pure (`docs/facade.md`).
- `lease.blood`, `idem.blood`, `retry.blood`, `timer.blood`, `audit.blood` and `record.blood` are
  the frozen 0.2.x layer on top of `Store`; same rule. All time is passed in, never read from a
  clock.
- `engine.blood` is the frozen 0.3.x/0.4.x composition layer; same rule. Keep its ordering guarantees
  when editing it: arm a timer before the transition it announces, release a lease only after the
  transition wins, and append the audit event only after the transition.
- A database backend goes in its own package behind the facade (`store-sql/`, `docs/postgres.md`);
  never add `pg`/`sql`/`sql.pg` to this package, and never let a provider type into a public
  signature. The core package stays dependency-free and `caps: []`.
- `store-sql/` is the separate `flowdb` package, pinned to the released core tag. Change the core,
  tag, then update its `Dep` tag; never point it at a branch. Its name must not sit under the `flow.`
  prefix (Blood refuses a package whose names collide with its dependency's).
- Every backend must pass `flow.store.check_store`. Never weaken or delete a conformance check to
  make a backend pass; report the violation instead.
- Tests live in sibling `*_tests.blood` files. New non-trivial logic needs a test.
- `examples/worker/` must keep depending only on published tags, never on `../..`: it is the
  consumability check for the release.
- At each release, `flowdb`'s `flow` dep must point at the **same** tag being cut; consumers then
  pin that one core tag. A different core tag on the adapter's edge makes `blood pkg lock` refuse
  the workspace with `pinned twice with different hash`.
- SQL that is meant to be portable must also pass `store-sql/ci/pg-conformance.sh` (real Postgres).
  SQLite alone does not prove dialect neutrality: passing a number into a text function is the kind
  of thing only PostgreSQL rejects.
- Never report green without the command output. Report failures and skipped checks honestly.
