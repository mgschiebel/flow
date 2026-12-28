#!/bin/sh
# Live Postgres conformance for flowdb: starts a throwaway Postgres in podman (or docker), runs the
# pgconformance binary against it and removes the container. This is the check the in-memory SQLite
# suite cannot give: real BYTEA, real function resolution, a real pool.
#
# Usage: sh ci/pg-conformance.sh          (from store-sql/)
# Exit: 0 pass, 1 a check failed, 2 blocked (no container engine or image).
set -u

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
cd "$root/pg" || exit 1

engine=""
for candidate in podman docker; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" info >/dev/null 2>&1; then
        engine=$candidate
    fi
done
if [ -z "$engine" ]; then
    printf 'pg-conformance: blocked: no usable podman or docker\n'
    exit 2
fi

bin=../target/blood/pgconformance
if [ ! -x "$bin" ]; then
    mkdir -p ../target/blood
    blood build pgconformance.main -o "$bin" >/dev/null || exit 1
fi

port=${FLOW_PG_PORT:-55434}
password="conformance-secret"
name="flowdb-pg-conformance-$$"

cleanup() {
    "$engine" rm -f "$name" >/dev/null 2>&1
}
trap cleanup EXIT INT TERM

if ! "$engine" run -d --rm --name "$name" \
    -e "POSTGRES_PASSWORD=$password" \
    -e POSTGRES_USER=flow \
    -e POSTGRES_DB=flow \
    -p "127.0.0.1:$port:5432" \
    docker.io/library/postgres:17-alpine >/dev/null 2>&1; then
    printf 'pg-conformance: blocked: could not start postgres:17-alpine\n'
    exit 2
fi

tries=0
while [ "$tries" -lt 120 ]; do
    if "$engine" exec "$name" pg_isready -U flow -d flow >/dev/null 2>&1; then
        break
    fi
    tries=$((tries + 1))
    sleep 0.5
done
if ! "$engine" exec "$name" pg_isready -U flow -d flow >/dev/null 2>&1; then
    printf 'pg-conformance: postgres did not become ready\n'
    exit 1
fi

printf 'pg-conformance: postgres ready on 127.0.0.1:%s (%s)\n' "$port" "$engine"
FLOW_PG_URL="postgres://flow:$password@127.0.0.1:$port/flow" "$bin"
status=$?
if [ "$status" -eq 0 ]; then
    printf 'pg-conformance: ok\n'
fi
exit "$status"
