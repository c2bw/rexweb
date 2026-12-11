#!/usr/bin/env bash
set -euo pipefail

export REXWEB_IMAGE=${1:?Pass a locally available RexWeb image}
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d)
trap 'docker compose down --volumes >/dev/null 2>&1 || true; rm -rf -- "$scratch"' EXIT
cd "$scratch"

cp "$root/deploy/docker-compose.remote.yml" compose.yml
export COMPOSE_PROJECT_NAME="rexweb-check-$$"
cat > compose.override.yml <<'YAML'
services:
  rexweb:
    ports: !override
      - "127.0.0.1::4000"
YAML

openssl rand -hex 24 | bash "$root/setup.sh" --password-stdin
docker compose run --rm --entrypoint /bin/sh rexweb -ec '
  test "$(id -u):$(id -g)" = 10001:10001
  for file in /run/secrets/secret_key_base /run/secrets/operator_password_hash; do
    test -r "$file"
    test "$(stat -c "%a %u:%g" "$file")" = "400 10001:10001"
  done
'
docker compose up -d
address=$(docker compose port rexweb 4000)
await_ready() {
  for _ in {1..100}; do
    if curl --silent --fail "http://$address/healthz" >/dev/null; then return; fi
    sleep 0.2
  done
  docker compose logs rexweb >&2
  return 1
}
await_ready
test "$(curl -s -o /dev/null -w '%{http_code}' "http://$address/readyz")" = 503
curl -fsS "http://$address/login" >/dev/null
docker compose exec -T rexweb /app/bin/rex_web eval '
  {:ok, db} = RexWeb.Store.open("/var/lib/rexweb/rexweb.db")
  :ok = RexWeb.Store.put_preference(db, "compose_verification", true)
  RexWeb.Store.close(db)
'
docker compose stop --timeout 10
test "$(docker inspect -f '{{.State.ExitCode}}' "$(docker compose ps -aq rexweb)")" = 0
docker compose up -d --force-recreate
address=$(docker compose port rexweb 4000)
await_ready
docker compose exec -T rexweb /app/bin/rex_web eval '
  {:ok, db} = RexWeb.Store.open("/var/lib/rexweb/rexweb.db")
  {:ok, %{"compose_verification" => true}} = RexWeb.Store.list_preferences(db)
  RexWeb.Store.close(db)
'
