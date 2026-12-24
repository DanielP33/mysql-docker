#!/usr/bin/env bash
# Disposable GitHub-hosted CI only: no existing database or user host changes.
set -euo pipefail

[[ "${GITHUB_ACTIONS:-}" == true && -n "${RUNNER_TEMP:-}" ]] || {
  echo 'Run this regression only on an isolated GitHub Actions runner.'
  exit 2
}
umask 077

lab="$(mktemp -d "$RUNNER_TEMP/mysql-compose-test.XXXXXX")"
project="mysql-regression-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
cp docker-compose.yml "$lab/docker-compose.yml"
env_file="$lab/.env"

compose() {
  env -u MYSQL_ROOT_PASSWORD docker compose --project-name "$project" \
    --project-directory "$lab" -f "$lab/docker-compose.yml" --env-file "$env_file" "$@"
}

cleanup() {
  if [[ -f "$env_file" ]]; then
    compose down --remove-orphans >/dev/null 2>&1 || true
    rm -f -- "$env_file"
  fi
}
trap cleanup EXIT

check() {
  local label="$1" actual="$2" expected="$3"
  if [[ "$actual" != "$expected" ]]; then
    printf 'FAIL: %s: expected %q, got %q\n' "$label" "$expected" "$actual"
    exit 1
  fi
  printf 'PASS: %s\n' "$label"
}

expect_config_error() {
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf 'FAIL: %s unexpectedly passed Compose validation\n' "$label"
    exit 1
  fi
  printf 'PASS: %s\n' "$label"
}

expect_config_error 'missing password is rejected' \
  env -u MYSQL_ROOT_PASSWORD docker compose --env-file /dev/null config --quiet
expect_config_error 'empty password is rejected' \
  env MYSQL_ROOT_PASSWORD= docker compose --env-file /dev/null config --quiet
expect_config_error 'blank checked-in .env.example cannot start a database' \
  env -u MYSQL_ROOT_PASSWORD docker compose --env-file .env.example config --quiet

git check-ignore -q -- .env
git check-ignore -q -- mysql/mysql/ibdata1
git ls-files --error-unmatch .env.example >/dev/null
echo 'PASS: local environment and data ignored; blank template tracked.'

# A per-run secret with literal interpolation/shell metacharacters, not a real credential.
# No shell eval is used. It must survive .env parsing and actual MySQL authentication.
export TEST_PASSWORD="$(openssl rand -hex 24)"' $CI_SQL_PASSWORD_SENTINEL # spaces & ; $(printf unintended)'
export CI_SQL_PASSWORD_SENTINEL='unexpected-expansion'
echo "::add-mask::$TEST_PASSWORD"
printf "MYSQL_ROOT_PASSWORD='%s'\n" "$TEST_PASSWORD" > "$env_file"
# Inspect interpolation inputs rather than serialized model output. The latter
# can encode literal dollars for reuse and is not the container environment.
compose config --environment | python3 -c '
import os, sys
expected = os.environ["TEST_PASSWORD"]
entries = [line.partition("=")[2] for line in sys.stdin.read().splitlines()
           if line.startswith("MYSQL_ROOT_PASSWORD=")]
if entries != [expected]:
    raise SystemExit("literal password changed in the Compose interpolation environment")
print("PASS: Compose .env interpolation input preserved exactly")
'
compose config --quiet

mysql_query_with() {
  local password="$1" sql="$2"
  compose exec -T -e MYSQL_PWD="$password" mysql \
    mysql --protocol=tcp --host=127.0.0.1 --user=root \
    --connect-timeout=3 --batch --skip-column-names -e "$sql"
}

mysql_query() {
  mysql_query_with "$TEST_PASSWORD" "$1"
}

wait_for_mysql() {
  for ((seconds=0; seconds<120; seconds+=2)); do
    if [[ "$(mysql_query 'SELECT 1' 2>/dev/null || true)" == 1 ]]; then
      return 0
    fi
    sleep 2
  done
  echo 'MySQL did not become ready; inspect the disposable container status.'
  compose ps -a
  return 1
}

expect_sql_error() {
  local label="$1" code="$2" sql="$3" output
  if output="$(mysql_query "$sql" 2>&1)"; then
    printf 'FAIL: %s was unexpectedly accepted\n' "$label"
    exit 1
  fi
  if [[ "$output" != *"ERROR $code ("* ]]; then
    printf 'FAIL: %s (expected MySQL ERROR %s)\n' "$label" "$code"
    exit 1
  fi
  printf 'PASS: %s (expected MySQL ERROR %s)\n' "$label" "$code"
}

expect_bad_password() {
  local label="$1" password="$2" output
  if output="$(mysql_query_with "$password" 'SELECT 1' 2>&1)"; then
    printf 'FAIL: %s was unexpectedly accepted\n' "$label"
    exit 1
  fi
  if [[ "$output" != *'ERROR 1045 ('* ]]; then
    printf 'FAIL: %s (expected access denied, MySQL ERROR 1045)\n' "$label"
    exit 1
  fi
  printf 'PASS: %s (expected MySQL ERROR 1045)\n' "$label"
}

compose up -d
container_id="$(compose ps -a -q mysql)"
docker inspect --format '{{json .Config.Env}}' "$container_id" | python3 -c '
import json, os, sys
entries = [line.partition("=")[2] for line in json.load(sys.stdin)
           if line.startswith("MYSQL_ROOT_PASSWORD=")]
assert entries == [os.environ["TEST_PASSWORD"]], "container password differs from .env"
print("PASS: container received the exact literal password")
'
wait_for_mysql
check 'published host binding' "$(compose port mysql 3306)" '127.0.0.1:3306'
version="$(mysql_query 'SELECT VERSION()')"
[[ "$version" == 8.4.* ]]
echo "PASS: MySQL $version authenticated with literal special-character password"

# Probe the actual published TCP endpoint, not merely Compose metadata.
python3 - <<'PY'
import socket
with socket.create_connection(("127.0.0.1", 3306), timeout=5) as connection:
    with connection.makefile("rb") as stream:
        header = stream.read(4)
        assert len(header) == 4, "incomplete MySQL packet header"
        payload = stream.read(int.from_bytes(header[:3], "little"))
        assert len(payload) > 1 and payload[0] == 10, "missing MySQL protocol handshake"
print("PASS: published localhost endpoint returned a genuine MySQL handshake")
PY

expect_bad_password 'incorrect credential is rejected' 'invalid-ci-password'
mysql_query 'CREATE DATABASE ci_smoke; CREATE TABLE ci_smoke.parent (id INT PRIMARY KEY) ENGINE=InnoDB; CREATE TABLE ci_smoke.marker (id INT PRIMARY KEY, parent_id INT NOT NULL, CONSTRAINT fk_parent FOREIGN KEY (parent_id) REFERENCES ci_smoke.parent(id)) ENGINE=InnoDB; INSERT INTO ci_smoke.parent VALUES (1); INSERT INTO ci_smoke.marker VALUES (42,1);'
check 'valid row and foreign-key relationship' "$(mysql_query 'SELECT id FROM ci_smoke.marker WHERE parent_id=1')" 42
expect_sql_error 'duplicate primary key rejected' 1062 'INSERT INTO ci_smoke.marker VALUES (42,1)'
expect_sql_error 'unknown foreign key rejected' 1452 'INSERT INTO ci_smoke.marker VALUES (43,2)'
expect_sql_error 'referenced parent delete rejected' 1451 'DELETE FROM ci_smoke.parent WHERE id=1'
check 'transaction rollback leaves committed fixture intact' "$(mysql_query 'START TRANSACTION; INSERT INTO ci_smoke.marker VALUES (99,1); ROLLBACK; SELECT COUNT(*) FROM ci_smoke.marker;')" 1

compose restart mysql
wait_for_mysql
check 'committed row survives container restart' "$(mysql_query 'SELECT id FROM ci_smoke.marker')" 42
compose stop
compose up -d
wait_for_mysql
check 'committed row survives stop/start' "$(mysql_query 'SELECT id FROM ci_smoke.marker')" 42
compose down
compose up -d
wait_for_mysql
check 'committed row survives removal/recreation' "$(mysql_query 'SELECT id FROM ci_smoke.marker')" 42

# Validate the documented warning: a .env edit does not rotate an initialized account.
new_password="$(openssl rand -hex 24)"
echo "::add-mask::$new_password"
printf "MYSQL_ROOT_PASSWORD='%s'\n" "$new_password" > "$env_file"
compose up -d --force-recreate
wait_for_mysql
expect_bad_password 'changing .env alone does not rotate existing root credential' "$new_password"
check 'existing root credential and data remain usable' "$(mysql_query 'SELECT id FROM ci_smoke.marker')" 42

# Probe apostrophe handling independently, on a fresh lab. Never print the password
# or raw bootstrap error; the official entrypoint may reject SQL quote characters.
cleanup
lab="$(mktemp -d "$RUNNER_TEMP/mysql-compose-test.XXXXXX")"
project="mysql-apostrophe-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
cp docker-compose.yml "$lab/docker-compose.yml"
env_file="$lab/.env"
export TEST_PASSWORD="$(openssl rand -hex 24)""'suffix"
echo "::add-mask::$TEST_PASSWORD"
python3 - "$env_file" <<'PY'
import os, sys
from pathlib import Path
value = os.environ["TEST_PASSWORD"].replace("'", "\\'")
Path(sys.argv[1]).write_text("MYSQL_ROOT_PASSWORD='" + value + "'\n", encoding="utf-8")
PY
compose config --format json | python3 -c '
import json, os, sys
assert json.load(sys.stdin)["services"]["mysql"]["environment"]["MYSQL_ROOT_PASSWORD"] == os.environ["TEST_PASSWORD"], "escaped apostrophe changed during Compose parsing"
print("PASS: escaped apostrophe survived Compose parsing")
'
compose up -d
quote_supported=0
for ((seconds=0; seconds<60; seconds+=2)); do
  if [[ "$(mysql_query 'SELECT 1' 2>/dev/null || true)" == 1 ]]; then
    quote_supported=1
    break
  fi
  container="$(compose ps -a -q mysql)"
  if [[ -n "$container" ]] && [[ "$(docker inspect --format '{{.State.Status}}' "$container")" == exited ]]; then
    break
  fi
  sleep 2
done
if [[ "$quote_supported" == 1 ]]; then
  echo 'PASS: apostrophe password authenticated in the fresh MySQL lab'
elif compose logs mysql 2>&1 | grep 'ERROR 1064' >/dev/null; then
  echo 'KNOWN LIMITATION (upstream MySQL container initialization): apostrophe password causes MySQL ERROR 1064; prefer a long random hexadecimal password.'
else
  echo 'FAIL: fresh apostrophe-password diagnostic failed for an unexpected reason.'
  compose ps -a
  exit 1
fi

echo 'PASS: actual Compose credential guard, authentication, host handshake, schema constraints, rollback, persistence and existing-data credential behavior.'
