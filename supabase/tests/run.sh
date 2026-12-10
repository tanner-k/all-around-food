#!/usr/bin/env bash
# Disposable SQL integration checks. No host ports, volumes or hosted credentials.
set -euo pipefail
cd "$(dirname "$0")/../.."
container=""
image="pgvector/pgvector:pg17@sha256:5b07d56d9dff59b4dcfa6bb385f1870c9c4a2f30389bab4444e8d361e0739061"
log="$(mktemp)"
cleanup() {
  if [[ -n "$container" ]]; then
    docker rm -fv "$container" >/dev/null 2>&1 || true
  fi
  rm -f "$log"
}
trap cleanup EXIT

container="$(docker run --detach --network none \
  --env POSTGRES_HOST_AUTH_METHOD=trust --env POSTGRES_DB=aaf_sync_task1 "$image")"
ready=false
for _ in {1..60}; do
  if docker exec "$container" pg_isready -h 127.0.0.1 -U postgres -d aaf_sync_task1 >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 1
done
if [[ "$ready" != true ]]; then
  docker logs "$container"
  exit 1
fi
docker exec "$container" mkdir -p /tmp/supabase/migrations /tmp/supabase/tests
for source in supabase/migrations/*.sql supabase/tests/*.sql; do
  docker cp "$source" "$container:/tmp/$source"
done
run_sql() {
  if docker exec \
    -e AAF_TEST_DISPOSABLE_PROJECT=YES \
    -e AAF_TEST_OWNER_ID=11111111-1111-4111-8111-111111111111 \
    -e AAF_TEST_OTHER_ID=22222222-2222-4222-8222-222222222222 \
    "$container" psql -X -U postgres -d aaf_sync_task1 -v ON_ERROR_STOP=1 \
    -f "/tmp/$1" >"$log" 2>&1; then
    echo "PASS $1"
  else
    cat "$log"
    exit 1
  fi
}
run_sql supabase/tests/bootstrap.sql
for migration in supabase/migrations/000*.sql; do run_sql "$migration"; done
# Exercise upgrade/backfill inside a rollback before applying the migration.
run_sql supabase/tests/shared_enqueue.sql
run_sql supabase/migrations/20261210184124_shared_import_enqueue.sql
for suite in library_sync shared_imports library_fingerprint shared_enqueue shared_enqueue_concurrency; do
  run_sql "supabase/tests/$suite.sql"
done
