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
cp mysql-password-guard.sh "$lab/mysql-password-guard.sh"
bash -n "$lab/mysql-password-guard.sh"
env_file="$lab/.env"

compose() {
  env -u MYSQL_ROOT_PASSWORD docker compose --project-name "$project" \
    --project-directory "$lab" -f "$lab/docker-compose.yml" --env-file "$env_file" "$@"
}

cleanup() {
  local failed=0 remaining_containers remaining_networks
  if [[ -f "$env_file" ]]; then
    compose down --remove-orphans >/dev/null 2>&1 || failed=1
    rm -f -- "$env_file"
  fi
  remaining_containers="$(docker ps -aq --filter "label=com.docker.compose.project=$project")" || failed=1
  remaining_networks="$(docker network ls -q --filter "label=com.docker.compose.project=$project")" || failed=1
  if [[ "$failed" != 0 || -n "$remaining_containers" || -n "$remaining_networks" ]]; then
    echo 'FAIL: disposable Compose project cleanup did not complete.'
    return 1
  fi
  echo 'PASS: disposable Compose project containers and network removed.'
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

compose up -d --wait --wait-timeout 120
container_id="$(compose ps -a -q mysql)"
check 'TCP readiness health check' "$(docker inspect --format '{{.State.Health.Status}}' "$container_id")" healthy
docker inspect --format '{{json .Mounts}}' "$container_id" | python3 -c '
import json,sys
mounts = json.load(sys.stdin)
assert any(m["Destination"] == "/usr/local/bin/mysql-password-guard.sh" and not m["RW"] for m in mounts)
print("PASS: guard is a read-only mount")
'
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
compose up -d --wait --wait-timeout 120
wait_for_mysql
check 'committed row survives stop/start' "$(mysql_query 'SELECT id FROM ci_smoke.marker')" 42
compose down
compose up -d --wait --wait-timeout 120
wait_for_mysql
check 'committed row survives removal/recreation' "$(mysql_query 'SELECT id FROM ci_smoke.marker')" 42

# Validate the documented warning: a .env edit does not rotate an initialized account.
new_password="$(openssl rand -hex 24)"
echo "::add-mask::$new_password"
printf "MYSQL_ROOT_PASSWORD='%s'\n" "$new_password" > "$env_file"
compose up -d --wait --wait-timeout 120 --force-recreate
wait_for_mysql
expect_bad_password 'changing .env alone does not rotate existing root credential' "$new_password"
check 'existing root credential and data remain usable' "$(mysql_query 'SELECT id FROM ci_smoke.marker')" 42

# Initialization-only guard must not block an already initialized database,
# even when the ignored environment value contains an apostrophe.
ignored_password="$(openssl rand -hex 24)"'ignored'"'suffix"
echo "::add-mask::$ignored_password"
export IGNORED_PASSWORD="$ignored_password"
python3 - "$env_file" <<'PY'
import os, sys
from pathlib import Path
value = os.environ["IGNORED_PASSWORD"].replace("'", "\\'")
Path(sys.argv[1]).write_text("MYSQL_ROOT_PASSWORD='" + value + "'\n", encoding="utf-8")
PY
compose config --format json | python3 -c '
import json, os, sys
assert json.load(sys.stdin)["services"]["mysql"]["environment"]["MYSQL_ROOT_PASSWORD"] == os.environ["IGNORED_PASSWORD"]
print("PASS: quote-containing changed environment value parsed exactly")
'
compose up -d --wait --wait-timeout 120 --force-recreate
wait_for_mysql
expect_bad_password 'initialized DB does not adopt quote-containing environment value' "$ignored_password"
check 'initialized DB restarts despite ignored quote-containing value' "$(mysql_query 'SELECT id FROM ci_smoke.marker')" 42

# Fresh data must be rejected before the official entrypoint starts; previous
# CI reproduced ERROR 1064 from upstream, and this lab no longer lets that
# invalid value reach upstream. Each case uses a separate disposable project.
expect_guard_rejection() {
  local label="$1" value="$2" logs container status suffix
  cleanup
  lab="$(mktemp -d "$RUNNER_TEMP/mysql-guard-test.XXXXXX")"
  suffix="${lab##*.}"
  project="mysql-guard-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}-${suffix,,}"
  cp docker-compose.yml "$lab/docker-compose.yml"
  cp mysql-password-guard.sh "$lab/mysql-password-guard.sh"
  env_file="$lab/.env"
  export TEST_PASSWORD="$value"
  if [[ "$value" =~ [^[:space:]] && ! "$value" =~ [[:cntrl:]] ]]; then
    echo "::add-mask::$TEST_PASSWORD"
  fi
  python3 - "$env_file" <<'PY'
import os, sys
from pathlib import Path
value = os.environ["TEST_PASSWORD"].replace("'", "\\'")
Path(sys.argv[1]).write_text("MYSQL_ROOT_PASSWORD='" + value + "'\n", encoding="utf-8")
PY
  compose config --format json | python3 -c '
import json, os, sys
assert json.load(sys.stdin)["services"]["mysql"]["environment"]["MYSQL_ROOT_PASSWORD"] == os.environ["TEST_PASSWORD"], "guard test password changed during Compose parsing"
'
  # --wait turns the early container exit into a failing start command.
  if compose up -d --wait --wait-timeout 20 >"$lab/start.log" 2>&1; then
    printf 'FAIL: %s unexpectedly started a database\n' "$label"
    exit 1
  fi
  container="$(compose ps -a -q mysql)"
  [[ -n "$container" ]] || { echo "FAIL: no guarded container found"; exit 1; }
  status="$(docker inspect --format '{{.State.ExitCode}} {{.State.Status}}' "$container")"
  check "$label returned the guard exit code" "$status" '64 exited'
  logs="$(compose logs --no-color mysql 2>&1)"
  [[ "$logs" == *'Initialization password rejected:'* ]] || {
    printf 'FAIL: %s lacked the guard diagnostic\n' "$label"; exit 1;
  }
  [[ "$logs" != *'Entrypoint script for MySQL Server'* ]] || {
    printf 'FAIL: %s reached upstream initialization\n' "$label"; exit 1;
  }
  if [[ "$value" =~ [^[:space:]] && "$logs" == *"$value"* ]]; then
    printf 'FAIL: %s echoed the rejected value\n' "$label"; exit 1
  fi
  [[ ! -d "$lab/mysql/mysql/mysql" ]] || {
    printf 'FAIL: %s initialized system database files\n' "$label"; exit 1;
  }
  printf 'PASS: %s rejected before MySQL initialization; no credential printed\n' "$label"
}

expect_guard_rejection 'apostrophe' "$(openssl rand -hex 24)"'prefix'"'suffix"
expect_guard_rejection 'backslash' "$(openssl rand -hex 24)"'prefix\suffix'
expect_guard_rejection 'control character' "$(openssl rand -hex 24)"$'prefix\tsuffix'
expect_guard_rejection 'whitespace-only password' '   '

cleanup
trap - EXIT
echo 'PASS: actual Compose credential guard, authentication, host handshake, schema constraints, rollback, persistence and existing-data credential behavior.'
