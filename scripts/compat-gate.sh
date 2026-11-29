#!/usr/bin/env bash
# Compatibility gate. Builds everything, then runs the full stack in a throwaway Compose project
# ("mse-gate") with its own volumes and ports, so a development stack and its data are never touched.
# Needs: JAVA_HOME = Oracle JDK 25.0.5, JAVA17_HOME = a JDK 17, Node 24.22.2, uv, running Docker.
set -uo pipefail

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"
run_dir="$root/runtime/compat-gate"
mkdir -p "$run_dir"
rm -f "$run_dir"/*.log
env_file="$run_dir/gate.env"
summary="$run_dir/summary.txt"
: > "$summary"
web_port=18080
web_https_port=18443
kafka_port=29092

secret() { od -An -N24 -tx1 /dev/urandom | tr -d ' \n'; }
execution_owner_password=$(secret)
execution_app_password=$(secret)
market_data_owner_password=$(secret)
market_data_app_password=$(secret)
trader_password=$(secret)
operator_password=$(secret)
# The browser test's counterparty; the Kafka outage step trades as it too.
counterparty_password=$(secret)
grafana_password=$(secret)
# The commit the simulator image is built from, which its worker reports with each bot run; .dirty when tracked files
# have uncommitted changes, so a build of them never passes for the commit.
revision=$(git -C "$root" rev-parse --short=12 HEAD)
[ -n "$(git -C "$root" status --porcelain --untracked-files=no)" ] && revision="$revision.dirty"
umask 077
cat > "$env_file" <<EOF
POSTGRES_PASSWORD=$(secret)
EXECUTION_DB_OWNER_PASSWORD=$execution_owner_password
EXECUTION_DB_APP_PASSWORD=$execution_app_password
MARKET_DATA_DB_OWNER_PASSWORD=$market_data_owner_password
MARKET_DATA_DB_APP_PASSWORD=$market_data_app_password
GRAFANA_ADMIN_PASSWORD=$grafana_password
DEV_OPERATOR_PASSWORD=$operator_password
DEV_TRADER_PASSWORD=$trader_password
MSE_EXPORT_TOKEN=$(secret)
MSE_SIMULATOR_TOKEN=$(secret)
MSE_SIMULATOR_REVISION=$revision
WEB_HOST_PORT=$web_port
WEB_HTTPS_HOST_PORT=$web_https_port
POSTGRES_HOST_PORT=25432
KAFKA_HOST_PORT=$kafka_port
FLINK_UI_HOST_PORT=28081
PROMETHEUS_HOST_PORT=29090
GRAFANA_HOST_PORT=23000
EOF

# MSYS_NO_PATHCONV only here: Git Bash must not rewrite container paths, but Maven still needs its conversion.
compose() { MSYS_NO_PATHCONV=1 docker compose -p mse-gate --env-file runtime/compat-gate/gate.env --profile full --profile observability "$@"; }
mvnw() { sh "$root/mvnw" -B -ntp "$@"; }

log=/dev/null
note() { printf '%s\n' "$*" >> "$log"; }
fail() { printf '%s\n' "$*" >> "$log"; echo "  $*" >&2; return 1; }

assert_equal() { # what expected actual
  note "$1 => $3"
  [ "$(printf '%s' "$3" | tr -d '\r' | sed -e 's/[[:space:]]*$//')" = "$2" ] || fail "$1: expected '$2', got '$3'"
}
assert_match() { # what regex actual
  note "$1 => $3"
  printf '%s' "$3" | grep -Eq "$2" || fail "$1: expected /$2/, got '$3'"
}

password_of() {
  case "$1" in
    execution_owner) printf '%s' "$execution_owner_password" ;;
    execution_app) printf '%s' "$execution_app_password" ;;
    market_data_owner) printf '%s' "$market_data_owner_password" ;;
    market_data_app) printf '%s' "$market_data_app_password" ;;
  esac
}
psql_as() { # role database sql
  compose exec -T -e PGPASSWORD="$(password_of "$1")" postgres \
    psql -h 127.0.0.1 -v ON_ERROR_STOP=1 -U "$1" -d "$2" -Atc "$3" 2>&1
}
assert_sql() { # role database sql expected
  local output
  output=$(psql_as "$1" "$2" "$3") || { fail "$1@$2 '$3' failed: $output"; return 1; }
  assert_equal "$1@$2 $3" "$4" "$output"
}
assert_denied() { # role database sql
  local output
  if output=$(psql_as "$1" "$2" "$3"); then fail "$1@$2 was ALLOWED: $3"; return 1; fi
  note "$1@$2 '$3' => $output"
  printf '%s' "$output" | grep -q 'permission denied' || fail "$1@$2 failed for another reason: $output"
}

http_status() { curl -s -m 10 -o /dev/null -w '%{http_code}' "http://localhost:$web_port$1"; }
readiness() { compose exec -T "$1" curl -fsS http://localhost:8080/actuator/health/readiness 2>&1; }

class_version() { # classpath class major
  assert_match "$2 bytecode" "major version: $3" "$("$JAVA_HOME/bin/javap" -v -cp "$1" "$2" | grep 'major version')"
}

smoke() { # module test phase; the Avro step sets the simulation and minute both phases share
  mvnw -f "$1" test-compile failsafe:integration-test failsafe:verify \
    "-Dit.test=$2" -Dfailsafe.failIfNoSpecifiedTests=true "-Dsmoke.kafka=localhost:$kafka_port" \
    "-Dsmoke.simulationId=$smoke_simulation" "-Dsmoke.minute=$smoke_minute" "-Dsmoke.phase=$3" >> "$log" 2>&1
}

flink_rest() { # path
  compose exec -T flink-jobmanager curl -fsS "http://localhost:8081$1" 2>/dev/null
}

flink_job() { flink_rest /jobs/overview | grep -o '"jid":"[0-9a-f]*","name":"mse-analytics"[^}]*"state":"RUNNING"' | cut -d'"' -f4; }

flink_count() { # job counter: the first match is in the checkpoint counts
  flink_rest "/jobs/$1/checkpoints" | grep -o "\"$2\":[0-9]*" | head -n 1 | cut -d: -f2
}

step() { # name function
  local name=$1 started=$SECONDS line
  log="$run_dir/$(printf '%s' "$name" | tr -cs 'A-Za-z0-9' '-' | tr 'A-Z' 'a-z').log"
  : > "$log"
  if "$2"; then
    line=$(printf 'PASS  %-44s %5ds' "$name" $((SECONDS - started)))
    echo "$line"; echo "$line" >> "$summary"
  else
    line=$(printf 'FAIL  %-44s %5ds' "$name" $((SECONDS - started)))
    echo "$line"; echo "$line" >> "$summary"
    echo "Log: $log"
    return 1
  fi
}

toolchain() {
  [ -n "${JAVA_HOME:-}" ] || { fail 'JAVA_HOME is not set'; return 1; }
  [ -n "${JAVA17_HOME:-}" ] || { fail 'JAVA17_HOME is not set'; return 1; }
  local properties
  properties=$("$JAVA_HOME/bin/java" -XshowSettings:properties -version 2>&1)
  assert_match 'JAVA_HOME version' 'java\.version = 25\.0\.5' "$properties" &&
    assert_match 'JAVA_HOME vendor' 'java\.vendor = Oracle' "$properties" &&
    assert_match 'JAVA17_HOME' 'version "17\.' "$("$JAVA17_HOME/bin/java" -version 2>&1)" &&
    assert_match 'Maven wrapper' 'Apache Maven 3\.9\.16' "$(mvnw -v 2>&1)" &&
    assert_equal 'Node' 'v24.22.2' "$(node --version)" &&
    assert_match 'Docker server' '[0-9]' "$(docker version --format '{{.Server.Version}}')"
}

maven_verify() {
  mvnw clean verify >> "$log" 2>&1 &&
    mvnw -f event-contracts/pom.xml -DskipTests install >> "$log" 2>&1 &&
    class_version services/execution-service/target/classes com.mia_princz.mse.execution.ExecutionServiceApplication 69 &&
    class_version services/market-data-service/target/classes com.mia_princz.mse.marketdata.MarketDataServiceApplication 69 &&
    class_version analytics-job/target/analytics-job.jar com.mia_princz.mse.analytics.AnalyticsJob 61 &&
    class_version event-contracts/target/event-contracts-0.3.0.jar com.mia_princz.mse.contracts.events.TradeExecuted 61
}

frontend() {
  (cd web && npm ci && npm run api:check && npm run typecheck && npm run lint && npm test && npm run build) >> "$log" 2>&1 &&
    [ -f web/dist/index.html ]
}

simulator() {
  (cd simulator && uv sync --frozen) >> "$log" 2>&1 &&
    assert_equal 'Python' 'Python 3.14.10' "$(cd simulator && uv run --frozen python --version)" &&
    (cd simulator && uv run --frozen ruff check . && uv run --frozen ruff format --check . && uv run --frozen pytest -q) >> "$log" 2>&1
}

stack_up() {
  compose down -v --remove-orphans >> "$log" 2>&1
  compose up -d --build --wait --wait-timeout 480 >> "$log" 2>&1
}

runtimes() {
  local service version uid
  for service in execution-service market-data-service; do
    version=$(compose exec -T "$service" java -version 2>&1)
    assert_match "$service JDK" 'version "25\.0\.5"' "$version" || return 1
    assert_match "$service vendor" 'Java\(TM\) SE' "$version" || return 1
  done
  assert_match 'Flink JDK' 'version "17\.' "$(compose exec -T flink-taskmanager java -version 2>&1)" || return 1
  assert_match 'Flink job' '"state":"RUNNING"' "$(compose exec -T flink-jobmanager curl -fsS http://localhost:8081/jobs/overview)" || return 1
  for service in execution-service market-data-service web simulator flink-taskmanager; do
    uid=$(compose exec -T "$service" id -u | tr -d '\r')
    note "$service uid => $uid"
    [ "$uid" != "0" ] || { fail "$service runs as root"; return 1; }
  done
}

kafka_topics() {
  local describe
  describe=$(compose exec -T kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe 2>&1)
  assert_match mse.trades.v1 'Topic: mse\.trades\.v1[[:space:]].*PartitionCount: 3[[:space:]].*retention\.ms=604800000' "$describe" &&
    assert_match mse.market.v1 'Topic: mse\.market\.v1[[:space:]].*PartitionCount: 3[[:space:]].*cleanup\.policy=compact' "$describe" &&
    assert_match mse.candles.v1 'Topic: mse\.candles\.v1[[:space:]].*PartitionCount: 3[[:space:]].*retention\.ms=604800000' "$describe"
}

migrations() {
  assert_sql execution_app execution_db 'SELECT service_name FROM service_identity' execution-service &&
    assert_sql market_data_app market_data_db 'SELECT service_name FROM service_identity' market-data-service &&
    assert_sql execution_owner execution_db "SELECT DISTINCT installed_by || ':' || success FROM flyway_schema_history" execution_owner:true &&
    assert_sql market_data_owner market_data_db "SELECT DISTINCT installed_by || ':' || success FROM flyway_schema_history" market_data_owner:true &&
    assert_sql execution_owner execution_db "SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tableowner <> 'execution_owner'" 0 &&
    assert_sql market_data_owner market_data_db "SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tableowner <> 'market_data_owner'" 0 &&
    assert_sql market_data_owner market_data_db "SELECT count(*) FROM pg_tables WHERE tablename = 'spring_session'" 0
}

isolation() {
  local role
  for role in execution_owner execution_app; do assert_denied "$role" market_data_db 'SELECT 1' || return 1; done
  for role in market_data_owner market_data_app; do assert_denied "$role" execution_db 'SELECT 1' || return 1; done
  for role in execution_owner execution_app market_data_owner market_data_app; do assert_denied "$role" postgres 'SELECT 1' || return 1; done
  assert_denied execution_app execution_db 'CREATE TABLE intruder (id INT)' &&
    assert_denied market_data_app market_data_db 'CREATE TABLE intruder (id INT)' &&
    assert_denied execution_app execution_db 'DELETE FROM flyway_schema_history' &&
    assert_denied market_data_app market_data_db 'DELETE FROM flyway_schema_history' &&
    assert_denied execution_owner execution_db 'CREATE EXTENSION dblink' &&
    assert_denied market_data_owner market_data_db 'CREATE EXTENSION dblink'
}

proxy_routes() {
  assert_equal /healthz 200 "$(http_status /healthz)" &&
    assert_equal 'proxy look-ups that failed at startup' 0 "$(compose logs --no-log-prefix web 2>&1 | grep -c 'could not be resolved')" &&
    assert_equal '/ (SPA)' 200 "$(http_status /)" &&
    assert_equal '/deep/link (SPA fallback)' 200 "$(http_status /deep/link)" &&
    assert_equal '/api/v1/orders (Execution, denied)' 401 "$(http_status /api/v1/orders)" &&
    assert_equal '/api/v1/me/tour (Execution, denied)' 401 "$(http_status /api/v1/me/tour)" &&
    assert_match '/api/v1/instruments (Market Data, public)' '"instruments":\[' "$(curl -s -m 10 "http://localhost:$web_port/api/v1/instruments")" &&
    assert_equal '/api/v1/instruments/x/orders (Market Data, denied)' 403 "$(http_status /api/v1/instruments/x/orders)" &&
    assert_match '/api/v1/market-events, no market yet (Market Data)' '"code":"INSTRUMENT_NOT_FOUND"' "$(curl -s -m 10 "http://localhost:$web_port/api/v1/market-events?instrumentId=00000000-0000-0000-0000-000000000001")" &&
    assert_match '/api/v1/instruments/{id}/market-quality, no market yet (Market Data, public)' '"code":"INSTRUMENT_NOT_FOUND"' \
      "$(curl -s -m 10 "http://localhost:$web_port/api/v1/instruments/00000000-0000-0000-0000-000000000001/market-quality?fromSequence=1&toSequence=1")" &&
    assert_equal '/api/v1/internal/x (blocked at proxy)' 404 "$(http_status /api/v1/internal/x)" &&
    assert_match '/internal/exports/trades serves the SPA, not the export' '^<!doctype html>' \
      "$(curl -s "http://localhost:$web_port/internal/exports/trades?instrumentId=00000000-0000-0000-0000-000000000001")" &&
    assert_match '/internal/simulator/assignment serves the SPA, not the assignment' '^<!doctype html>'       "$(curl -s "http://localhost:$web_port/internal/simulator/assignment")" &&
    assert_match '/actuator/health serves the SPA, not Actuator' '^<!doctype html>' "$(curl -s "http://localhost:$web_port/actuator/health")"
}

login_flow() {
  local base="http://localhost:$web_port/api/v1" jar="$run_dir/cookies.txt" token body added
  # Traders are added by the operator during setup, as on the setup screen; the dev trader first, to sign in as.
  api_login "$run_dir/operator-login.txt" operator "$operator_password" || return 1
  # The operator also trades: one session holds both roles.
  assert_match 'operator roles' '"roles":\["OPERATOR","TRADER"\]' \
    "$(curl -s -b "$run_dir/operator-login.txt" "$api/me")" || return 1
  added=$(api_command "$run_dir/operator-login.txt" /admin/traders \
    "{\"username\":\"trader\",\"password\":\"$trader_password\"}")
  assert_equal 'add the dev trader' 201 "$(status_of "$added")" || return 1
  token=$(curl -s -c "$jar" "$base/auth/csrf" | sed -E 's/.*"token":"([^"]+)".*/\1/')
  body=$(curl -s -b "$jar" -c "$jar" -H "X-CSRF-TOKEN: $token" -H 'Content-Type: application/json' \
    -d "{\"username\":\"trader\",\"password\":\"$trader_password\"}" "$base/auth/login")
  assert_match 'login user' '"username":"trader"' "$body" &&
    assert_match 'me' '"roles":\["TRADER"\]' "$(curl -s -b "$jar" "$base/me")"
}

browser_flow() {
  # The tests add their other traders through the operator API, in Playwright's global setup.
  (cd web && npx playwright install chromium &&
      E2E_BASE_URL="http://localhost:$web_port" E2E_TRADER_PASSWORD="$trader_password"         E2E_OPERATOR_PASSWORD="$operator_password" E2E_COUNTERPARTY_PASSWORD="$counterparty_password"         npm run e2e) >> "$log" 2>&1
}

bot_tokens() {
  # The browser test's setup provisioned two bots; each token is a file only its owner can read.
  assert_equal 'token directory' '700 mse' "$(compose exec -T execution-service stat -c '%a %U' /run/mse/bot-tokens)" &&
    assert_match 'token files' '^ *2 600 mse$' \
      "$(compose exec -T execution-service sh -c 'stat -c "%a %U" /run/mse/bot-tokens/*.token | uniq -c')" &&
    assert_equal 'the simulator token opens its assignment' 200 "$(internal_status MSE_SIMULATOR_TOKEN)" &&
    assert_equal 'the export token does not' 403 "$(internal_status MSE_EXPORT_TOKEN)"
}

internal_status() { # the variable holding the token, read inside the container so it never reaches this shell
  compose exec -T execution-service sh -c "curl -s -o /dev/null -w '%{http_code}' -H \"Authorization: Bearer \$$1\" http://localhost:8080/internal/simulator/assignment"
}

uuid() { cat /proc/sys/kernel/random/uuid 2>/dev/null || powershell.exe -NoProfile -Command '[guid]::NewGuid().ToString()' | tr -d '\r'; }

# The outage steps work through the proxy as users would: sessions, CSRF tokens and a fresh key per command.
api="http://localhost:$web_port/api/v1"
api_csrf() { curl -s -b "$1" -c "$1" "$api/auth/csrf" | sed -E 's/.*"token":"([^"]+)".*/\1/'; }
api_login() { # jar username password
  rm -f "$1"
  curl -s -b "$1" -c "$1" -H "X-CSRF-TOKEN: $(api_csrf "$1")" -H 'Content-Type: application/json' \
    -d "{\"username\":\"$2\",\"password\":\"$3\"}" "$api/auth/login" | grep -q "\"username\":\"$2\"" ||
    fail "login as $2"
}
api_command() { # jar path [json]: the body, then the status on the last line
  if [ -n "${3:-}" ]; then
    curl -s -b "$1" -H "X-CSRF-TOKEN: $(api_csrf "$1")" -H "Idempotency-Key: $(uuid)" \
      -H 'Content-Type: application/json' -d "$3" -w '\n%{http_code}' "$api$2"
  else
    curl -s -b "$1" -H "X-CSRF-TOKEN: $(api_csrf "$1")" -H "Idempotency-Key: $(uuid)" -X POST \
      -w '\n%{http_code}' "$api$2"
  fi
}
status_of() { printf '%s' "$1" | tail -n 1; }
body_of() { printf '%s' "$1" | sed '$d'; }
limit_order() { # instrument side price
  printf '{"instrumentId":"%s","side":"%s","type":"LIMIT","timeInForce":"GTC","quantity":1,"limitPrice":"%s"}' "$1" "$2" "$3"
}
retry() { # attempts command...: every two seconds until the command succeeds
  local attempts=$1 i
  shift
  for i in $(seq 1 "$attempts"); do
    "$@" && return 0
    sleep 2
  done
  return 1
}

execution_sql() { psql_as execution_owner execution_db "$1" | tr -d '\r'; }
market_data_sql() { psql_as market_data_app market_data_db "$1" | tr -d '\r'; }
# The current simulation, as both services define it: the one not closed or, once every one has, the one created last.
# Once the market has closed and a second simulation started, each simulation has its own NOVA and its own sequences,
# so every query below that means "the market" names this one.
current_simulation="(SELECT id FROM simulation ORDER BY state = 'CLOSED', created_at DESC, id DESC LIMIT 1)"
current_simulation_id() { execution_sql "SELECT $current_simulation"; }
nova() { execution_sql "SELECT id FROM instrument WHERE symbol = 'NOVA' AND simulation_id = $current_simulation"; }
every_nova() { # every simulation's NOVA, the oldest simulation first, each as the simulation, NOVA's id and its state
  execution_sql "SELECT string_agg(s.id || ' ' || i.id || ' ' || s.state, ',' ORDER BY s.created_at, s.id)
    FROM simulation s JOIN instrument i ON i.simulation_id = s.id WHERE i.symbol = 'NOVA'" | tr ',' '\n'
}
latest_bot_trade() {
  execution_sql "SELECT coalesce(max(t.trade_sequence), 0) FROM trades t JOIN account b ON b.id = t.buyer_account_id
    JOIN account s ON s.id = t.seller_account_id WHERE t.simulation_id = $current_simulation AND (b.kind = 'BOT' OR s.kind = 'BOT')"
}
bot_trade_after() { [ "$(latest_bot_trade)" -gt "$1" ] 2>/dev/null; }
listed_simulation() { curl -s -m 10 "$api/instruments" | grep -o '"simulationId":"[0-9a-f-]*"' | head -n 1 | cut -d'"' -f4; }
listed_nova() { # simulation: its instruments as Market Data lists them by the simulation's id, each as its id and venue state
  curl -s -m 10 "$api/instruments?simulationId=$1" | sed 's/"instrumentId"/\n&/g' |
    sed -nE 's/^"instrumentId":"([0-9a-f-]{36})"[^}]*"venueState":"([A-Z]+)".*/\1 \2/p' | paste -sd, -
}
listed_as() { [ "$(listed_nova "$1")" = "$2" ]; }
default_list_is() { [ "$(listed_simulation)" = "$1" ]; }
# NOVA's newest trade on the public tape: the current simulation's, the only one listed. The smoke tests' simulations
# are never listed.
published() {
  curl -s -m 10 "$api/instruments" | sed 's/"instrumentId"/\n&/g' | grep '"symbol":"NOVA"' |
    grep -o '"lastTradeSequence":"[0-9]*"' | grep -o '[0-9]*'
}
tape_reaches() { [ "$(published)" -ge "$1" ] 2>/dev/null; }
# The listing's own trade feed. Each instrument's session figures carry a feed too, and come first: the listing's is last.
feed_state() {
  curl -s -m 10 "$api/instruments" | grep -o '"feed":{"state":"[A-Z_]*"' | tail -n 1 | grep -o '[A-Z_]*"$' | tr -d '"'
}
feed_is() { [ "$(feed_state)" = "$1" ]; }
trades_behind() { curl -s -m 10 "$api/instruments/$1/candles" | grep -o '"tradesBehind":[0-9-]*' | cut -d: -f2; }
candles_behind() { [ "$(trades_behind "$1")" -gt 0 ] 2>/dev/null; }
candles_current() { [ "$(trades_behind "$1")" = 0 ]; }
outbox_pending() { execution_sql 'SELECT count(*) FROM outbox WHERE published_at IS NULL'; }
outbox_drained() { [ "$(outbox_pending)" = 0 ]; }
totals="SELECT count(*) || ' ' || sum(quantity) || ' ' || sum(price_cents * quantity) || ' ' || max(trade_sequence)"
# The session figures Market Data keeps with the tape, worked out from the tape itself: count, shares, notional,
# high, low and the last price by sequence. Equal after every rebuild: the counts double if instrument_session is
# left out of a wipe while the tape is replayed into it.
session_from_tape="SELECT count(*) || ' ' || sum(quantity) || ' ' || sum(price_cents * quantity) || ' ' || max(price_cents) || ' ' || min(price_cents) || ' ' || (array_agg(price_cents ORDER BY trade_sequence DESC))[1] FROM public_trade"
session_kept="SELECT trade_count || ' ' || volume || ' ' || notional_cents || ' ' || high_cents || ' ' || low_cents || ' ' || last_price_cents FROM instrument_session"
totals_match() { # [instrument], NOVA by default
  local instrument=${1:-$(nova)}
  [ "$(execution_sql "$totals FROM trades WHERE instrument_id = '$instrument'")" = \
    "$(market_data_sql "$totals FROM public_trade WHERE instrument_id = '$instrument'")" ]
}
every_nova_totals() { # Execution's trade totals for every simulation's NOVA, in every_nova's order
  local entry
  # docker compose exec reads standard input, so each query is given none, and the list is left to the loop.
  every_nova | while read -r entry; do
    execution_sql "$totals FROM trades WHERE instrument_id = '$(printf '%s' "$entry" | cut -d' ' -f2)'" < /dev/null
  done | paste -sd'|' -
}

start_bot_run() { # jar seed: prints the run's ID
  local started
  started=$(api_command "$1" /admin/bot-runs "{\"marketMakers\":1,\"noise\":1,\"seed\":$2,\"commandsPerSecond\":\"4.00\"}")
  note "start: $(printf '%s' "$started" | tr '\n' ' ')"
  body_of "$started" | sed -nE 's/.*"runId":"([0-9a-f-]{36})".*/\1/p' | grep . || fail "no run started: $started"
}
run_stopped() { curl -s -b "$1" "$api/admin/bot-runs?limit=1" | grep -q '"status":"STOPPED"'; }
stop_bot_run() { # jar run
  note "stop: $(api_command "$1" "/admin/bot-runs/$2/stop" | tr '\n' ' ')"
  retry 30 run_stopped "$1" || { fail "run $2 did not stop"; return 1; }
  assert_equal 'bot orders left open' 0 "$(execution_sql "SELECT count(*) FROM orders o JOIN account a ON a.id = o.account_id
    WHERE o.simulation_id = $current_simulation AND a.kind = 'BOT' AND o.state IN ('OPEN', 'PARTIALLY_FILLED')")"
}

api_status() { curl -s -m 10 -o /dev/null -w '%{http_code}' -b "$1" "$api$2"; } # jar path

set_up_market() { # jar: as the browser test set up the first simulation, then open; prints NOVA's ID
  # NOVA at 100.00, the trader and the counterparty with 100,000.00 and 500 shares each, a market maker and a noise bot
  # with 10,000.00 and 100 shares each.
  local added instrument holdings username strategy
  added=$(api_command "$1" /admin/instruments '{"symbol":"NOVA","referencePrice":"100.00"}')
  assert_equal 'add NOVA' 201 "$(status_of "$added")" || return 1
  instrument=$(body_of "$added" | sed -nE 's/.*"instrumentId":"([0-9a-f-]{36})".*/\1/p')
  holdings=",\"holdings\":[{\"instrumentId\":\"$instrument\",\"quantity\":"
  for username in trader counterparty; do
    assert_equal "fund $username" 201 "$(status_of "$(api_command "$1" /admin/accounts \
      "{\"username\":\"$username\",\"cash\":\"100000.00\"${holdings}500}]}")")" || return 1
  done
  for strategy in MARKET_MAKER NOISE; do
    assert_equal "provision a $strategy bot" 201 "$(status_of "$(api_command "$1" /admin/bots \
      "{\"count\":1,\"cash\":\"10000.00\"${holdings}100}],\"strategy\":\"$strategy\"}")")" || return 1
  done
  assert_equal 'open the market' 200 "$(status_of "$(api_command "$1" /admin/market/open)")" || return 1
  printf '%s' "$instrument"
}

ledger_check() { # simulation: its balances against its ledger, as Execution's startup reconciliation compares them
  # Each account's cash and shares, in total and reserved. How many differ, then how many were compared.
  local cash="'00000000-0000-0000-0000-000000000000'::uuid"
  execution_sql "WITH l AS (SELECT e.account_id, coalesce(e.instrument_id, $cash) AS asset, sum(e.delta) AS total,
      coalesce(sum(e.delta) FILTER (WHERE e.bucket = 'RESERVED'), 0) AS reserved
      FROM ledger_entry e JOIN account a ON a.id = e.account_id WHERE a.simulation_id = '$1' AND a.kind <> 'ISSUANCE' GROUP BY 1, 2),
    b AS (SELECT c.account_id, $cash AS asset, c.total_cents AS total, c.reserved_cents AS reserved
      FROM cash_balance c JOIN account a ON a.id = c.account_id WHERE a.simulation_id = '$1'
      UNION ALL SELECT p.account_id, p.instrument_id, p.total_quantity, p.reserved_quantity
      FROM position p JOIN account a ON a.id = p.account_id WHERE a.simulation_id = '$1')
    SELECT count(*) FILTER (WHERE coalesce(l.total, 0) <> coalesce(b.total, 0) OR coalesce(l.reserved, 0) <> coalesce(b.reserved, 0))
      || ' ' || count(*) FROM l FULL JOIN b ON l.account_id = b.account_id AND l.asset = b.asset"
}

# A bot's read with the token the close step copied inside Execution's container, so the token never reaches this shell.
copied_bot_read() {
  compose exec -T execution-service sh -c "curl -s -o /dev/null -w '%{http_code}' -H \"Authorization: Bearer \$(cat /tmp/closed-bot.token)\" http://localhost:8080/api/v1/portfolio"
}

trader_round_trip() { # jar: a resting order placed and cancelled, then the balances read
  local placed order
  placed=$(api_command "$1" /orders "$(limit_order "$(nova)" BUY 1.00)")
  assert_equal 'the trader places an order' 201 "$(status_of "$placed")" || return 1
  order=$(body_of "$placed" | sed -nE 's/.*"orderId":"([0-9a-f-]{36})".*/\1/p')
  assert_equal 'and cancels it' 200 "$(status_of "$(api_command "$1" "/orders/$order/cancel")")" &&
    assert_match 'and reads the balances' '"cash":\{"total"' "$(curl -s -m 10 -b "$1" "$api/portfolio")"
}

reconciled() { # [instrument...]
  # Every stored candle exact. A candle missing altogether reconciles too, so for each instrument named the candles must
  # also cover every trade the export has: an instrument whose candles were never computed would pass otherwise.
  local report instrument short i
  for i in $(seq 1 60); do
    report=$(compose exec -T market-data-service curl -fsS http://localhost:8080/internal/reconciliation/candles 2>&1)
    short=0
    for instrument in "$@"; do
      printf '%s' "$report" | grep -Eq "$(covered_pattern "$instrument")" || short=1
    done
    [ "$short" = 0 ] && break
    sleep 2
  done
  note "reconciliation => $report"
  assert_match 'candles reconcile with the trade export' '"reconciled":true' "$report" &&
    assert_match 'candles were checked' '"candlesChecked":[1-9]' "$report" || return 1
  for instrument in "$@"; do
    assert_match "the candles of $instrument cover every exported trade" "$(covered_pattern "$instrument")" "$report" || return 1
  done
}
covered_pattern() {
  printf '"instrumentId":"%s","candlesThroughTradeSequence":"([1-9][0-9]*)","exportedThroughTradeSequence":"%s"' "$1" '\1'
}

bot_trading() {
  # The operator starts a run for the two bots the browser test provisioned: a market maker and a noise bot.
  # The simulator follows it, their trades reach the public market data, and a stop ends with the stop confirmed
  # and no bot order left open: the maker's resting quotes are cancelled.
  local base="http://localhost:$web_port/api/v1" jar="$run_dir/operator-cookies.txt" run status open
  local sequence=0 published=0 before i
  local bot_trades="SELECT coalesce(max(t.trade_sequence), 0) FROM trades t JOIN account b ON b.id = t.buyer_account_id JOIN account s ON s.id = t.seller_account_id WHERE b.kind = 'BOT' OR s.kind = 'BOT'"
  csrf() { curl -s -b "$jar" -c "$jar" "$base/auth/csrf" | sed -E 's/.*"token":"([^"]+)".*/\1/'; }
  curl -s -b "$jar" -c "$jar" -H "X-CSRF-TOKEN: $(csrf)" -H 'Content-Type: application/json' \
    -d "{\"username\":\"operator\",\"password\":\"$operator_password\"}" "$base/auth/login" >> "$log" 2>&1
  # The browser test's run left bot trades behind; only a newer one shows this run trading.
  before=$(psql_as execution_owner execution_db "$bot_trades" | tr -d '\r')
  assert_match 'bot trades before the run' '^[0-9]+$' "$before" || return 1
  run=$(curl -s -b "$jar" -H "X-CSRF-TOKEN: $(csrf)" -H 'Content-Type: application/json' -H "Idempotency-Key: $(uuid)" \
    -d '{"marketMakers":1,"noise":1,"seed":7,"commandsPerSecond":"4.00"}' "$base/admin/bot-runs")
  note "start: $run"
  run=$(printf '%s' "$run" | sed -nE 's/.*"runId":"([0-9a-f-]{36})".*/\1/p')
  assert_match 'bot run started' '^[0-9a-f-]{36}$' "$run" || return 1
  for i in $(seq 1 60); do
    sequence=$(psql_as execution_owner execution_db "$bot_trades" | tr -d '\r')
    [ "${sequence:-0}" -gt "$before" ] 2>/dev/null && break
    sleep 2
  done
  assert_match 'latest bot trade sequence' '^[1-9][0-9]*$' "$sequence" &&
    [ "$sequence" -gt "$before" ] || { fail "no bot trade after $before; latest $sequence"; return 1; }
  for i in $(seq 1 30); do
    published=$(curl -s -m 10 "http://localhost:$web_port/api/v1/instruments" |
      grep -o '"lastTradeSequence":"[0-9]*"' | grep -o '[0-9]*' | sort -n | tail -1)
    [ "${published:-0}" -ge "$sequence" ] && break
    sleep 2
  done
  assert_match "public tape reached bot trade $sequence" '^[0-9]+$' "$published" &&
    [ "$published" -ge "$sequence" ] || { fail "public tape at '$published', bot trade at $sequence"; return 1; }
  # While the run trades, the operator's health summary, through the proxy, counts the last minute's commands.
  local health
  health=$(curl -s -b "$jar" "$base/admin/health")
  note "health: $health"
  assert_match 'health: commands in the last minute' '"committed":[1-9]' "$health" &&
    assert_match 'health: writer available' '"available":true' "$health" &&
    assert_match 'health: outbox admitting' '"admitting":true' "$health" || return 1
  # The run's window so far, measured from the public market data while the market maker quotes both sides of NOVA.
  # Measured before the stop: the stop cancels its quotes, so the minute that ends the run is one-sided.
  local window quality measured
  window=$(execution_sql "SELECT b.start_sequence || '&toSequence=' || s.last_command_sequence
    FROM bot_run b JOIN simulation s ON s.id = b.simulation_id WHERE b.id = '$run'")
  quality="http://localhost:$web_port/api/v1/instruments/$(nova)/market-quality?fromSequence=$window"
  for i in $(seq 1 15); do
    measured=$(curl -s -m 10 "$quality")
    printf '%s' "$measured" | grep -Eq '"twoSidedMinutes":[1-9]' && break
    sleep 2
  done
  note "market quality $window => $measured"
  assert_match "the run's window has two-sided minutes" '"twoSidedMinutes":[1-9]' "$measured" &&
    assert_match "the run's window has an average spread" '"averageSpread":"[0-9]+\.[0-9]{4}"' "$measured" || return 1
  curl -s -b "$jar" -H "X-CSRF-TOKEN: $(csrf)" -H "Idempotency-Key: $(uuid)" -X POST \
    "$base/admin/bot-runs/$run/stop" >> "$log" 2>&1
  for i in $(seq 1 30); do
    status=$(curl -s -b "$jar" "$base/admin/bot-runs?limit=1" | grep -o '"status":"[A-Z]*"' | head -1)
    [ "$status" = '"status":"STOPPED"' ] && break
    sleep 2
  done
  open="SELECT count(*) FROM orders o JOIN account a ON a.id = o.account_id
    WHERE a.kind = 'BOT' AND o.state IN ('OPEN', 'PARTIALLY_FILLED')"
  assert_equal 'run status after the stop' '"status":"STOPPED"' "$status" &&
    assert_equal 'the worker confirmed it, after placing orders' 't' \
      "$(psql_as execution_owner execution_db "SELECT stopped_at IS NOT NULL AND placed > 0 FROM bot_run WHERE id = '$run'" | tr -d '\r')" &&
    assert_equal 'bot orders left open' 0 "$(psql_as execution_owner execution_db "$open" | tr -d '\r')" || return 1
  # With the run, the worker reported the commit this gate built its image from, once.
  local listed
  listed=$(curl -s -b "$jar" "$base/admin/bot-runs?limit=1")
  note "listed: $listed"
  assert_match 'the worker reports the commit built' "\"version\":\"[^\"]*\\+${revision//./\\.}\"" "$listed" &&
    assert_match 'one manifest for the run' '"reports":1[,}]' "$listed" || return 1
  # The bots' commands were timed: Prometheus has a bucket edge at each latency budget, and the queue's size.
  local scrape
  scrape=$(compose exec -T execution-service curl -fsS http://localhost:8080/actuator/prometheus 2>&1 |
    grep -E '^mse_(commands_seconds_bucket\{command="place",outcome="committed",le="0\.(15|5)"\}|writer_queue_capacity) ')
  assert_match 'place latency bucket at 150 ms' 'le="0\.15"\} [1-9]' "$scrape" &&
    assert_match 'place latency bucket at 500 ms' 'le="0\.5"\} [1-9]' "$scrape" &&
    assert_match 'writer queue capacity' 'mse_writer_queue_capacity 256' "$scrape"
}

projected_candles() {
  # The restart step's smoke candle, as Market Data stored it: four trades, 15 shares, notional 1,513.00.
  local sql stored i
  sql="SELECT trade_count || ' ' || volume || ' ' || notional_cents || ' ' || source_max_trade_sequence
    FROM candle_1m WHERE simulation_id = '$smoke_simulation'"
  for i in $(seq 1 30); do
    stored=$(psql_as market_data_app market_data_db "$sql" | tr -d '\r')
    [ "$stored" = '4 15 151300 4' ] && break
    sleep 2
  done
  assert_equal 'smoke candle in candle_1m: trades, volume, notional, sequence' '4 15 151300 4' "$stored" || return 1
  # And through the proxy's public API, with the VWAP worked out: 1,513.00 / 15 = 100.8667, rounded to 100.87.
  local instrument
  instrument=$(psql_as market_data_app market_data_db \
    "SELECT instrument_id FROM candle_1m WHERE simulation_id = '$smoke_simulation'" | tr -d '\r')
  assert_match 'smoke candle from the candles API' '"tradeCount":4,"notional":"1513.00","vwap":"100.87"' \
    "$(curl -s -m 10 "http://localhost:$web_port/api/v1/instruments/$instrument/candles?from=$smoke_minute")"
}

reconciled_candles() {
  # Every instrument Execution has, its candles checked against the trade export: the trades from the browser test
  # and the bots, computed by the job across its restart. Exact, or the step fails with the mismatches.
  reconciled
}

independence() {
  compose stop market-data-service >> "$log" 2>&1 &&
    assert_match 'instruments with Market Data down' '^50[24]$' "$(http_status /api/v1/instruments)" &&
    assert_equal 'orders with Market Data down' 401 "$(http_status /api/v1/orders)" &&
    assert_match 'Execution readiness' '"status":"UP"' "$(readiness execution-service)" &&
    compose start market-data-service >> "$log" 2>&1 &&
    compose up -d --no-deps --wait --wait-timeout 180 market-data-service >> "$log" 2>&1 &&
    compose stop execution-service >> "$log" 2>&1 &&
    assert_match 'orders with Execution down' '^50[24]$' "$(http_status /api/v1/orders)" &&
    assert_equal 'instruments with Execution down' 200 "$(http_status /api/v1/instruments)" &&
    assert_match 'Market Data readiness' '"status":"UP"' "$(readiness market-data-service)" &&
    compose start execution-service >> "$log" 2>&1 &&
    compose up -d --no-deps --wait --wait-timeout 180 execution-service >> "$log" 2>&1
}

avro_pipeline() {
  smoke_simulation=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || powershell.exe -NoProfile -Command '[guid]::NewGuid().ToString()' | tr -d '\r')
  smoke_minute=$(date -u +%Y-%m-%dT%H:%M:00Z)
  note "simulationId => $smoke_simulation, minute => $smoke_minute"
  smoke services/execution-service/pom.xml TradePublishSmoke first &&
    smoke services/market-data-service/pom.xml CandleConsumeSmoke first
}

flink_restart() {
  # A checkpoint that holds the Avro step's trades, then a JobManager restart that must resume from the newest one:
  # Flink records the restore and its path, and the next trade continues the same minute's candle exactly.
  local job before latest restored i
  job=$(flink_job)
  before=$(flink_count "$job" completed)
  # Two more completed checkpoints: the second was triggered after the trades were processed.
  for i in $(seq 1 30); do
    [ "$(flink_count "$job" completed)" -ge $((before + 2)) ] && break
    sleep 2
  done
  latest=$(flink_rest "/jobs/$job/checkpoints" | grep -o '"latest":{"completed":{[^}]*' | grep -o '"id":[0-9]*' | cut -d: -f2)
  note "job $job, newest completed checkpoint => $latest"
  assert_match 'checkpoint after the trades' '^[0-9]+$' "$latest" || return 1
  compose restart flink-jobmanager >> "$log" 2>&1 || return 1
  for i in $(seq 1 60); do
    restored=$(flink_job)
    [ -n "$restored" ] && [ "$(flink_count "$restored" restored)" = 1 ] && break
    sleep 2
  done
  # Restoring an older checkpoint would also give correct candles, after a longer replay, so the path is checked too.
  assert_match "restored from job $job at checkpoint $latest or later" \
    "\"external_path\":\"file:/opt/flink/checkpoints/$job/chk-[0-9]+\"" \
    "$(flink_rest "/jobs/$restored/checkpoints" | grep -o '"restored":{[^}]*}')" &&
    [ "$(flink_rest "/jobs/$restored/checkpoints" | grep -o '"restored":{"id":[0-9]*' | grep -o '[0-9]*$')" -ge "$latest" ] ||
    { fail "the restore was not the newest checkpoint of job $job"; return 1; }
  assert_match 'entry point' 'Resuming the analytics job from checkpoint /opt/flink/checkpoints/' \
    "$(compose logs --no-log-prefix flink-jobmanager 2>&1 | grep 'the analytics job' | tail -n 1)" &&
    assert_match 'checkpoint directories: the one resumed from and the running job' '^ *[12]$' \
      "$(compose exec -T flink-jobmanager sh -c 'ls /opt/flink/checkpoints | wc -l')" &&
    smoke services/execution-service/pom.xml TradePublishSmoke after-restart &&
    smoke services/market-data-service/pom.xml CandleConsumeSmoke after-restart
}

flink_outage() {
  # With the analytics job down, the bots keep trading: their trades commit and reach the public tape, a trader places
  # and cancels, and balances read as usual. Only the candles fall behind, and they say so. The job then resumes from
  # its checkpoint, and the candles catch up and reconcile exactly.
  local operator="$run_dir/outage-operator.txt" trader="$run_dir/outage-trader.txt" run before during
  api_login "$operator" operator "$operator_password" && api_login "$trader" trader "$trader_password" || return 1
  before=$(latest_bot_trade)
  run=$(start_bot_run "$operator" 13) || return 1
  retry 60 bot_trade_after "$before" || { fail "no bot trade after $before"; return 1; }
  compose stop flink-taskmanager flink-jobmanager >> "$log" 2>&1 || return 1
  before=$(latest_bot_trade)
  retry 60 bot_trade_after "$before" || { fail "no bot trade after $before with Flink down"; return 1; }
  during=$(latest_bot_trade)
  retry 30 tape_reaches "$during" || { fail "public tape at '$(published)', bot trade at $during"; return 1; }
  trader_round_trip "$trader" || return 1
  retry 30 candles_behind "$(nova)" || { fail "candles say '$(trades_behind "$(nova)")' trades behind"; return 1; }
  note "candles behind with Flink down => $(trades_behind "$(nova)")"
  stop_bot_run "$operator" "$run" || return 1
  compose start flink-jobmanager flink-taskmanager >> "$log" 2>&1 || return 1
  retry 120 candles_current "$(nova)" ||
    { fail "candles still '$(trades_behind "$(nova)")' trades behind after the restart"; return 1; }
  reconciled
}

close_and_start() {
  # The operator closes the market while people's orders rest and a bot run trades. Every resting order is cancelled
  # and its hold released, the run ends with the close, the bots' tokens stop working, nothing more trades, and the
  # trader still reads their portfolio. Then the operator starts a second simulation by name, sets it up again with the
  # same symbol, the same traders and new bots, opens it, and people and bots trade in it, with sequences from 1. The
  # steps after this one run with both simulations in the database.
  local operator="$run_dir/close-operator.txt" trader="$run_dir/close-trader.txt"
  local counterparty="$run_dir/close-counterparty.txt"
  local closed old_nova listed lowest highest bid offer people cash shares cash_before shares_before before run close
  local sequence canceled
  local detail refused status portfolio started new nova last listing files bots
  api_login "$operator" operator "$operator_password" && api_login "$trader" trader "$trader_password" &&
    api_login "$counterparty" counterparty "$counterparty_password" || return 1
  closed=$(current_simulation_id)
  assert_match 'the current simulation, by its row and by the market status' "\"simulationId\":\"$closed\"" \
    "$(curl -s -m 10 -b "$operator" "$api/market")" || return 1
  old_nova=$(nova)
  cash="SELECT sum(c.total_cents) || ' ' || sum(c.reserved_cents) FROM cash_balance c JOIN account a ON a.id = c.account_id WHERE a.simulation_id = '$closed'"
  shares="SELECT sum(p.total_quantity) || ' ' || sum(p.reserved_quantity) FROM position p JOIN account a ON a.id = p.account_id WHERE a.simulation_id = '$closed'"
  # A bot's token, copied inside the container while it still works, to send again once the close revoked it.
  compose exec -T execution-service sh -c 'umask 077; cp $(ls /run/mse/bot-tokens/*.token | head -n 1) /tmp/closed-bot.token' >> "$log" 2>&1
  assert_equal 'a bot read before the close' 200 "$(copied_bot_read)" || return 1
  # The run starts before the people's orders: its bots take their idea of NOVA's value from the book they first see,
  # and a book holding only the two orders below would put it halfway between them.
  before=$(latest_bot_trade)
  run=$(start_bot_run "$operator" 19) || return 1
  retry 60 bot_trade_after "$before" || { fail "no bot trade after $before"; return 1; }
  # The people's orders rest at the lowest and the highest price NOVA takes, so no price the bots reach fills them.
  listed=$(curl -s -m 10 "$api/instruments" | sed 's/"instrumentId"/\n&/g' | grep '"symbol":"NOVA"')
  assert_equal "NOVA in Market Data's list" "$old_nova" \
    "$(printf '%s' "$listed" | sed -nE 's/^"instrumentId":"([0-9a-f-]{36})".*/\1/p')" || return 1
  lowest=$(printf '%s' "$listed" | sed -nE 's/.*"tick":"([0-9.]+)".*/\1/p')
  highest=$(printf '%s' "$listed" | sed -nE 's/.*"maxPrice":"([0-9.]+)".*/\1/p')
  bid=$(api_command "$trader" /orders "$(limit_order "$old_nova" BUY "$lowest")")
  assert_equal 'the trader bids at the lowest price' 201 "$(status_of "$bid")" &&
    assert_match 'and the bid rests' '"state":"OPEN"' "$(body_of "$bid")" || return 1
  offer=$(api_command "$counterparty" /orders "$(limit_order "$old_nova" SELL "$highest")")
  assert_equal 'the counterparty offers at the highest' 201 "$(status_of "$offer")" &&
    assert_match 'and the offer rests' '"state":"OPEN"' "$(body_of "$offer")" || return 1
  note "the people's orders => BUY $lowest, SELL $highest, last trade $(printf '%s' "$listed" | grep -o '"lastPrice":[^,]*' | head -n 1 | cut -d: -f2 | tr -d '"')"
  people="'$(body_of "$bid" | sed -nE 's/.*"orderId":"([0-9a-f-]{36})".*/\1/p')', '$(body_of "$offer" | sed -nE 's/.*"orderId":"([0-9a-f-]{36})".*/\1/p')'"
  cash_before=$(execution_sql "$cash")
  shares_before=$(execution_sql "$shares")
  assert_match 'cash in total, and held for orders, before the close' '^[1-9][0-9]* [1-9][0-9]*$' "$cash_before" &&
    assert_match 'shares in total, and held for orders, before the close' '^[1-9][0-9]* [1-9][0-9]*$' "$shares_before" || return 1
  note "bot orders resting before the close => $(execution_sql "SELECT count(*) FROM orders o JOIN account a ON a.id = o.account_id
    WHERE o.simulation_id = '$closed' AND a.kind = 'BOT' AND o.state IN ('OPEN', 'PARTIALLY_FILLED')")"

  close=$(api_command "$operator" /admin/market/close)
  assert_equal 'the operator closes the market' 200 "$(status_of "$close")" || return 1
  sequence=$(body_of "$close" | sed -nE 's/.*"commandSequence":"([0-9]+)".*/\1/p')
  canceled=$(body_of "$close" | sed -nE 's/.*"canceledOrders":([0-9]+).*/\1/p')
  assert_equal 'runs the close ended' 1 "$(body_of "$close" | sed -nE 's/.*"endedRuns":([0-9]+).*/\1/p')" &&
    assert_equal 'orders still resting' 0 \
      "$(execution_sql "SELECT count(*) FROM orders WHERE simulation_id = '$closed' AND state IN ('OPEN', 'PARTIALLY_FILLED')")" &&
    assert_equal 'orders cancelled with MARKET_CLOSED, as many as the close says' "$canceled" \
      "$(execution_sql "SELECT count(*) FROM orders WHERE simulation_id = '$closed' AND state = 'CANCELED' AND reason = 'MARKET_CLOSED'")" &&
    assert_equal "the people's two orders among them" 'CANCELED MARKET_CLOSED,CANCELED MARKET_CLOSED' \
      "$(execution_sql "SELECT string_agg(state || ' ' || reason, ',') FROM orders WHERE id IN ($people)")" &&
    assert_equal 'cash in total as before, none held' "${cash_before%% *} 0" "$(execution_sql "$cash")" &&
    assert_equal 'shares in total as before, none held' "${shares_before%% *} 0" "$(execution_sql "$shares")" &&
    assert_match "the closed simulation's balances match its ledger: differing, compared" '^0 [1-9][0-9]*$' \
      "$(ledger_check "$closed")" || return 1
  figures_computed() { curl -s -m 10 -b "$operator" "$api/admin/bot-runs/$run" | grep -q '"figures":{'; }
  retry 15 figures_computed || { fail "run $run has no figures"; return 1; }
  detail=$(curl -s -m 10 -b "$operator" "$api/admin/bot-runs/$run")
  note "run => $detail"
  assert_match 'the run: stopped' "\"runId\":\"$run\",\"status\":\"STOPPED\"" "$detail" &&
    assert_match 'the run: ended by the close, at its sequence' "\"endSequence\":\"$sequence\",\"endedBy\":\"MARKET_CLOSE\"" "$detail" &&
    assert_equal "the run's figures, per strategy" 'MARKET_MAKER NOISE' \
      "$(printf '%s' "$detail" | sed 's/.*"figures"://' | grep -o '"strategy":"[A-Z_]*"' | cut -d'"' -f4 | sort | paste -sd' ' -)" &&
    assert_match "the closed simulation's bot tokens: unrevoked, of all" '^0 [2-9][0-9]*$' \
      "$(execution_sql "SELECT count(*) FILTER (WHERE t.revoked_at IS NULL) || ' ' || count(*) FROM api_token t
        JOIN account a ON a.id = t.account_id WHERE a.simulation_id = '$closed'")" &&
    assert_equal 'a bot read after the close' 401 "$(copied_bot_read)" || return 1
  compose exec -T execution-service rm -f /tmp/closed-bot.token >> "$log" 2>&1
  refused=$(api_command "$trader" /orders "$(limit_order "$old_nova" BUY 1.00)")
  assert_equal 'an order after the close' 422 "$(status_of "$refused")" &&
    assert_match 'is refused as final' '"code":"MARKET_CLOSED"' "$(body_of "$refused")" || return 1
  refused=$(api_command "$operator" /admin/bot-runs '{"marketMakers":1,"noise":1,"seed":21,"commandsPerSecond":"4.00"}')
  assert_equal 'a bot run after the close' 409 "$(status_of "$refused")" &&
    assert_match 'is refused as final' '"code":"MARKET_CLOSED"' "$(body_of "$refused")" || return 1
  status=$(curl -s -m 10 -b "$operator" "$api/market")
  assert_match 'the market status' "\"state\":\"CLOSED\",\"simulationId\":\"$closed\"" "$status" || return 1
  retry 15 listed_as "$closed" "$old_nova CLOSED"
  assert_equal "NOVA's venue state at Market Data" "$old_nova CLOSED" "$(listed_nova "$closed")" || return 1
  portfolio=$(curl -s -m 10 -b "$trader" "$api/portfolio")
  note "portfolio => $portfolio"
  assert_equal "the trader's final portfolio: cash, reserved, NOVA, reserved" \
    "$(execution_sql "SELECT (c.total_cents / 100) || '.' || lpad((c.total_cents % 100)::text, 2, '0') || ' 0.00 ' || p.total_quantity || ' 0'
      FROM account a JOIN app_user u ON u.id = a.owner_user_id JOIN cash_balance c ON c.account_id = a.id
      JOIN position p ON p.account_id = a.id AND p.instrument_id = '$old_nova' WHERE a.simulation_id = '$closed' AND u.username = 'trader'")" \
    "$(printf '%s' "$portfolio" | sed -nE 's/.*"cash":\{"total":"([0-9.]+)","available":"[0-9.]+","reserved":"([0-9.]+)"\}.*/\1 \2/p') $(printf '%s' "$portfolio" |
      sed 's/"instrumentId"/\n&/g' | grep "^\"instrumentId\":\"$old_nova\"" | sed -nE 's/.*"total":([0-9]+),"available":[0-9]+,"reserved":([0-9]+).*/\1 \2/p')" || return 1

  started=$(api_command "$operator" /admin/simulations '{"name":"Second simulation"}')
  assert_equal 'the operator starts a new simulation' 201 "$(status_of "$started")" || return 1
  new=$(body_of "$started" | sed -nE 's/.*"simulationId":"([0-9a-f-]{36})".*/\1/p')
  assert_match 'in setup, as its first command' '"state":"SETUP","commandSequence":"1"' "$(body_of "$started")" || return 1
  [ -n "$new" ] && [ "$new" != "$closed" ] || { fail 'the start answered with no new simulation'; return 1; }
  assert_equal 'the current simulation, by its row' "$new" "$(current_simulation_id)" &&
    assert_match 'the market status' "\"state\":\"SETUP\",\"simulationId\":\"$new\",\"name\":\"Second simulation\"" \
      "$(curl -s -m 10 -b "$operator" "$api/market")" &&
    assert_equal "the closed simulation's writer epoch, which no writer holds" 0 \
      "$(execution_sql "SELECT writer_epoch FROM simulation WHERE id = '$closed'")" &&
    assert_equal 'the trader has no account until funded' 403 "$(api_status "$trader" /portfolio)" || return 1
  nova=$(set_up_market "$operator") || return 1
  [ "$nova" != "$old_nova" ] || { fail 'the new NOVA has the closed NOVA id'; return 1; }
  assert_equal "NOVA by its symbol: the new simulation's" "$nova" "$(nova)" &&
    assert_equal 'the counterparty offers one share' 201 \
      "$(status_of "$(api_command "$counterparty" /orders "$(limit_order "$nova" SELL 100.00)")")" &&
    assert_match 'the trader buys it' '"state":"FILLED"' \
      "$(body_of "$(api_command "$trader" /orders "$(limit_order "$nova" BUY 100.00)")")" &&
    assert_equal "NOVA's trades from 1: first, last" '1 1' \
      "$(execution_sql "SELECT min(trade_sequence) || ' ' || max(trade_sequence) FROM trades WHERE instrument_id = '$nova'")" || return 1
  last=$(execution_sql "SELECT last_command_sequence FROM simulation WHERE id = '$new'")
  assert_equal 'a stored answer for each command from 1: count, first, last' "$last 1 $last" \
    "$(execution_sql "SELECT count(*) || ' ' || min(command_sequence) || ' ' || max(command_sequence) FROM command_result WHERE simulation_id = '$new'")" || return 1
  [ "$last" -lt "$(execution_sql "SELECT last_command_sequence FROM simulation WHERE id = '$closed'")" ] ||
    { fail "the new simulation's sequence $last did not start again"; return 1; }
  retry 15 default_list_is "$new"
  listing=$(curl -s -m 10 "$api/instruments")
  assert_equal 'the instrument list: the new simulation, its NOVA alone' "$new $nova" \
    "$(listed_simulation) $(printf '%s' "$listing" | grep -o '"instrumentId":"[0-9a-f-]*"' | cut -d'"' -f4 | paste -sd' ' -)" &&
    assert_equal "the closed simulation's list, by its id" "$old_nova CLOSED" "$(listed_nova "$closed")" &&
    assert_match "the closed NOVA's tape, by its id" '"trades":\[\{' "$(curl -s -m 10 "$api/instruments/$old_nova/trades")" &&
    assert_match "the closed NOVA's candles, by its id" '"candles":\[\{' "$(curl -s -m 10 "$api/instruments/$old_nova/candles")" || return 1
  run=$(start_bot_run "$operator" 23) || return 1
  retry 60 bot_trade_after 0 || { fail 'no bot trade in the new simulation'; return 1; }
  assert_match 'the simulator took up the new run' "^\\{\"runs\":\\[\\{\"runId\":\"$run\",\"status\":\"RUNNING\"" \
    "$(curl -s -m 10 -b "$operator" "$api/admin/bot-runs?limit=1")" || return 1
  files=$(compose exec -T execution-service ls /run/mse/bot-tokens | tr -d '\r' | sed 's/\.token$//' | LC_ALL=C sort | paste -sd' ' -)
  bots=$(execution_sql "SELECT id FROM account WHERE kind = 'BOT' AND simulation_id = '$new'" | LC_ALL=C sort | paste -sd' ' -)
  assert_equal "the bots' token files: the new bots' alone" "$bots" "$files" &&
    stop_bot_run "$operator" "$run" &&
    caught_up &&
    assert_match "the new simulation's balances match its ledger: differing, compared" '^0 [1-9][0-9]*$' "$(ledger_check "$new")"
}

dashboard() {
  # Grafana provisions the dashboard from the repository; every query on it must work against the live stack.
  GRAFANA_ADMIN_PASSWORD="$grafana_password" uv run --project simulator --frozen python scripts/check-dashboard.py \
    http://localhost:29090 http://localhost:23000 >> "$log" 2>&1
}

# Recovery steps: every projection table Market Data derives (service_identity is configuration, not derived).
projections="instrument_projection, market_snapshot, processed_event, projection_checkpoint, public_trade, instrument_session, session_minute, spread_minute, candle_1m"
feeds_live() { # all three Market Data feeds caught up and in contact with Kafka
  [ "$(compose exec -T market-data-service curl -fsS http://localhost:8080/actuator/prometheus 2>/dev/null |
    grep -c '^mse_feed_live{.*} 1')" = 3 ]
}
public_behind() { # Market Data's public trades are short of Execution's
  [ "$(market_data_sql "SELECT count(*) FROM public_trade WHERE instrument_id = '$(nova)'")" -lt \
    "$(execution_sql "SELECT count(*) FROM trades WHERE instrument_id = '$(nova)'")" ] 2>/dev/null
}
caught_up() {
  # Nothing waiting in the outbox. In every simulation, the closed one too: NOVA's trades all public with the same
  # totals, its session figures as its public trades add up, and Market Data listing it by the simulation's id in the
  # simulation's state. The default list is the current simulation's, its NOVA's candles are current, and every NOVA's
  # candles cover its trades and reconcile exactly.
  local novas simulation instrument state current
  retry 60 outbox_drained || { fail "outbox still holds $(outbox_pending) events"; return 1; }
  novas=$(every_nova)
  # The list on its own descriptor: docker compose exec reads standard input, and would take the rest of it.
  while read -r simulation instrument state <&3; do
    retry 60 totals_match "$instrument" || { fail "public trades differ from Execution's for $instrument"; return 1; }
    assert_equal "NOVA's public trades in $simulation ($state): count, shares, notional, last sequence" \
      "$(execution_sql "$totals FROM trades WHERE instrument_id = '$instrument'")" \
      "$(market_data_sql "$totals FROM public_trade WHERE instrument_id = '$instrument'")" || return 1
    assert_equal "NOVA's session figures in $simulation: as its public trades add up" \
      "$(market_data_sql "$session_from_tape WHERE instrument_id = '$instrument'")" \
      "$(market_data_sql "$session_kept WHERE instrument_id = '$instrument'")" || return 1
    retry 30 listed_as "$simulation" "$instrument $state"
    assert_equal "Market Data lists $simulation by its id: NOVA alone, $state" "$instrument $state" \
      "$(listed_nova "$simulation")" || return 1
  done 3<<EOF
$novas
EOF
  current=$(current_simulation_id)
  retry 30 default_list_is "$current"
  assert_equal "Market Data's default list: the current simulation's" "$current" "$(listed_simulation)" || return 1
  retry 120 candles_current "$(nova)" ||
    { fail "candles still '$(trades_behind "$(nova)")' trades behind"; return 1; }
  # Word splitting on purpose: one argument per NOVA.
  # shellcheck disable=SC2046
  reconciled $(printf '%s\n' "$novas" | cut -d' ' -f2)
}

crash_recovery() {
  # Execution is killed (SIGKILL) during a bot run, cutting off whatever was in flight. It must start again with its
  # startup reconciliation passing (it refuses to start on any mismatch), the bots must carry on, and their retries must
  # apply nothing twice. Once the run is stopped, every trade is public with the same totals and the candles reconcile.
  local operator="$run_dir/crash-operator.txt" run before
  api_login "$operator" operator "$operator_password" || return 1
  before=$(latest_bot_trade)
  run=$(start_bot_run "$operator" 17) || return 1
  retry 60 bot_trade_after "$before" || { fail "no bot trade after $before"; return 1; }
  compose kill -s SIGKILL execution-service >> "$log" 2>&1 || return 1
  note "killed after bot trade $(latest_bot_trade)"
  compose up -d --no-deps --wait --wait-timeout 240 execution-service >> "$log" 2>&1 ||
    { fail 'Execution did not become ready again: its startup reconciliation refused, or it never started'; return 1; }
  before=$(latest_bot_trade)
  retry 60 bot_trade_after "$before" || { fail "the bots did not trade again after the restart"; return 1; }
  api_login "$operator" operator "$operator_password" && stop_bot_run "$operator" "$run" && caught_up
}

projection_rebuild() {
  # Everything Market Data derived is deleted while it is stopped: instruments, books, tape, candles, the events it saw
  # and its checkpoints. Started again, it must rebuild all of it from Kafka's retained topics until every feed is live,
  # with the same trade totals as Execution and candles that reconcile exactly: for both simulations, the closed one
  # listed by its id as CLOSED and the current one listed by default.
  compose stop market-data-service >> "$log" 2>&1 || return 1
  psql_as market_data_owner market_data_db "TRUNCATE $projections" >> "$log" 2>&1 || { fail 'truncate failed'; return 1; }
  assert_equal 'public trades after the wipe' 0 "$(market_data_sql 'SELECT count(*) FROM public_trade')" || return 1
  compose start market-data-service >> "$log" 2>&1 &&
    compose up -d --no-deps --wait --wait-timeout 180 market-data-service >> "$log" 2>&1 || return 1
  retry 60 feeds_live || { fail 'the feeds did not all become live after the rebuild'; return 1; }
  caught_up
}

projection_retry() {
  # The trade projection's writes are refused for a while (INSERT revoked from Market Data's runtime role) while people
  # trade. The feed must keep retrying the same records, neither skipping them nor pausing for good; the public trades
  # stay behind meanwhile. Once the grant is back, every trade is public exactly once.
  local trader="$run_dir/retry-trader.txt" counterparty="$run_dir/retry-counterparty.txt" bought
  api_login "$trader" trader "$trader_password" &&
    api_login "$counterparty" counterparty "$counterparty_password" || return 1
  psql_as market_data_owner market_data_db 'REVOKE INSERT ON public_trade FROM market_data_app' >> "$log" 2>&1 ||
    { fail 'revoke failed'; return 1; }
  assert_equal 'the counterparty offers one share' 201 \
    "$(status_of "$(api_command "$counterparty" /orders "$(limit_order "$(nova)" SELL 87.70)")")" || return 1
  bought=$(api_command "$trader" /orders "$(limit_order "$(nova)" BUY 87.70)")
  assert_equal 'the trader buys it' 201 "$(status_of "$bought")" &&
    assert_match 'filled' '"state":"FILLED"' "$(body_of "$bought")" || return 1
  sleep 10
  public_behind || { fail 'the trade became public while its insert was refused'; return 1; }
  note "feed log: $(compose logs --no-log-prefix --since 30s market-data-service 2>&1 | grep -c 'reconnecting') retries"
  psql_as market_data_owner market_data_db 'GRANT INSERT ON public_trade TO market_data_app' >> "$log" 2>&1 ||
    { fail 'grant failed'; return 1; }
  retry 60 feeds_live || { fail 'the trade feed did not become live again'; return 1; }
  caught_up
}

# Security scanners, pinned by digest. Their vulnerability database is downloaded on every run, so a vulnerability
# published today can fail a run with no change here; scripts/security-report.py says which findings fail and why.
trivy_image="ghcr.io/aquasecurity/trivy@sha256:790fd66d1697395d8693d1acaa1ea702406a20f109b6fc7bac8db623eca6c06c"
gitleaks_image="ghcr.io/gitleaks/gitleaks@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f"
security_dir="$run_dir/security"
host_root=$( (cd "$root" && pwd -W) 2>/dev/null || printf '%s' "$root")
trivy() {
  MSYS_NO_PATHCONV=1 docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v mse-trivy-cache:/root/.cache \
    -v "$host_root:/repo" -w /repo "$trivy_image" "$@"
}

security_scan() {
  # Secrets in the whole git history; the npm and uv lockfiles and the Dockerfiles; every image Compose runs. The
  # Java dependencies are scanned in the images, as the jars that actually ship, so Maven Central isn't queried.
  local image name git_common git_dir scanned
  rm -rf "$security_dir" && mkdir -p "$security_dir" || return 1
  # In a worktree, .git is a file naming the git directory by a host path the container can't follow, so the
  # repository's git directory is mounted on its own. gitleaks reports no leaks when it can read no history, so a
  # scan that read no commits fails.
  git_common=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir) &&
    git_dir=$(git -C "$root" rev-parse --path-format=absolute --git-dir) || { fail 'no git directory'; return 1; }
  MSYS_NO_PATHCONV=1 docker run --rm -v "$host_root:/repo" -v "$git_common:/git" -e "GIT_DIR=/git${git_dir#"$git_common"}" \
    -e GIT_WORK_TREE=/repo -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0='*' \
    "$gitleaks_image" git /repo --redact --no-banner --exit-code 0 --report-format json \
    --report-path /repo/runtime/compat-gate/security/gitleaks.json >> "$log" 2>&1 || { fail 'gitleaks did not run'; return 1; }
  scanned=$(grep -ao '[0-9][0-9]* commits scanned' "$log" | tail -n 1 | cut -d' ' -f1)
  [ "${scanned:-0}" -gt 0 ] || { fail 'gitleaks read no commits'; return 1; }
  trivy fs . --scanners vuln,misconfig --ignorefile .trivyignore.yaml --skip-files '**/pom.xml' \
    --skip-dirs runtime --skip-dirs local-docs --skip-dirs '**/node_modules' --skip-dirs '**/target' \
    --skip-dirs '**/.venv' --skip-dirs web/dist --skip-dirs web/test-results \
    --format json --output runtime/compat-gate/security/trivy-repo.json --quiet >> "$log" 2>&1 ||
    { fail 'the repository scan did not run'; return 1; }
  for image in $(compose config --images | sort -u); do
    case "$image" in
      *@sha256:*) name="third-party-$(printf '%s' "${image%%@*}" | tr '/:' '--')" ;;
      *) name="own-$(printf '%s' "$image" | tr '/:' '--')" ;;
    esac
    trivy image "$image" --scanners vuln --format json --output "runtime/compat-gate/security/image-$name.json" \
      --quiet >> "$log" 2>&1 || { fail "the scan of $image did not run"; return 1; }
  done
  uv run --project simulator --frozen python scripts/security-report.py "$security_dir" >> "$log" 2>&1 ||
    fail "something to fix here; see $security_dir/summary.md"
}

security_surface() {
  # What a browser and the network see: HTTPS with a certificate for this machine's names and nothing older than
  # TLS 1.2, security headers on every kind of response over either scheme, the session cookie Secure exactly when
  # the client used HTTPS, and nothing published beyond localhost.
  local base="http://localhost:$web_port" secure="https://localhost:$web_https_port" jar="$run_dir/surface-cookies.txt"
  local ca=runtime/compat-gate/web-tls.crt path headers token cookie ports url version handshake session answer
  # The certificate the web container made on its first start, trusted here as a browser trusts it once accepted, so
  # each request checks it names the host asked for. A path relative to the repository: Docker gets it unconverted,
  # which on Windows means as typed.
  rm -f "$ca"
  compose cp web:/etc/nginx/tls/tls.crt "$ca" >> "$log" 2>&1 || { fail 'no certificate in the web container'; return 1; }
  for url in "https://localhost:$web_https_port" "https://127.0.0.1:$web_https_port"; do
    assert_equal "$url/healthz, certificate verified" 200 \
      "$(curl -s -m 10 --cacert "$ca" -o /dev/null -w '%{http_code}' "$url/healthz")" || return 1
  done
  # Asked by a client that offers each protocol, so a refusal is the server's.
  for version in tls1_3 tls1_2 tls1_1 tls1; do
    handshake=$(compose exec -T web sh -c \
      "openssl s_client -connect localhost:8443 -$version -cipher DEFAULT@SECLEVEL=0 < /dev/null 2>&1" |
      tr -d '\r' | grep -E 'Cipher is|alert')
    case $version in
      tls1_3 | tls1_2) assert_match "$version accepted" 'Cipher is [A-Z0-9]' "$handshake" ;;
      *) assert_match "$version refused" 'alert protocol version' "$handshake" ;;
    esac || return 1
  done
  for url in "$base" "$secure"; do
    # The app, each service and the proxy's own 404. Execution sends HSTS over HTTPS, which the proxy drops.
    for path in / /api/v1/instruments /api/v1/auth/csrf /api/v1/nowhere; do
      headers=$(curl -s -m 10 --cacert "$ca" -o /dev/null -D - "$url$path" | tr -d '\r' | tr 'A-Z' 'a-z')
      assert_match "$url$path content security policy" "^content-security-policy: default-src 'self';.*frame-ancestors 'none'" "$headers" &&
        assert_equal "$url$path nosniff, once" 1 "$(printf '%s\n' "$headers" | grep -c '^x-content-type-options: nosniff$')" &&
        assert_equal "$url$path never framed, once" 1 "$(printf '%s\n' "$headers" | grep -c '^x-frame-options: deny$')" &&
        assert_match "$url$path referrer policy" '^referrer-policy: no-referrer$' "$headers" || return 1
      printf '%s\n' "$headers" | grep -q '^server: nginx/' && { fail "$url$path names the nginx version"; return 1; }
      printf '%s\n' "$headers" | grep -q '^strict-transport-security:' && { fail "$url$path sends HSTS"; return 1; }
    done
  done
  # The CSRF token belongs to the session, so it is fetched as a plain-HTTP client would; logging in rotates the
  # session, and the new cookie shows the attributes.
  rm -f "$jar"
  token=$(curl -s -b "$jar" -c "$jar" "$base/api/v1/auth/csrf" | sed -E 's/.*"token":"([^"]+)".*/\1/')
  cookie=$(curl -s -o /dev/null -D - -b "$jar" -c "$jar" -H "X-CSRF-TOKEN: $token" -H 'X-Forwarded-Proto: https' \
    -H 'Content-Type: application/json' -d "{\"username\":\"trader\",\"password\":\"$trader_password\"}" \
    "$base/api/v1/auth/login" | tr -d '\r' | grep -i '^set-cookie: SESSION=')
  assert_match 'session cookie behind HTTPS' '; Secure; HttpOnly; SameSite=Lax' "${cookie#*;}" || return 1
  rm -f "$jar"
  token=$(curl -s -b "$jar" -c "$jar" "$base/api/v1/auth/csrf" | sed -E 's/.*"token":"([^"]+)".*/\1/')
  cookie=$(curl -s -o /dev/null -D - -b "$jar" -c "$jar" -H "X-CSRF-TOKEN: $token" -H 'Content-Type: application/json' \
    -d "{\"username\":\"trader\",\"password\":\"$trader_password\"}" "$base/api/v1/auth/login" | tr -d '\r' |
    grep -i '^set-cookie: SESSION=')
  printf '%s' "$cookie" | grep -q 'Secure' && { fail "session cookie over plain HTTP is Secure: ${cookie#*;}"; return 1; }
  # Signed in over HTTPS itself, with no forwarded header, the cookie is Secure and works for the API.
  rm -f "$jar"
  token=$(curl -s --cacert "$ca" -b "$jar" -c "$jar" "$secure/api/v1/auth/csrf" | sed -E 's/.*"token":"([^"]+)".*/\1/')
  cookie=$(curl -s --cacert "$ca" -o /dev/null -D - -b "$jar" -c "$jar" -H "X-CSRF-TOKEN: $token" \
    -H 'Content-Type: application/json' -d "{\"username\":\"trader\",\"password\":\"$trader_password\"}" \
    "$secure/api/v1/auth/login" | tr -d '\r' | grep -i '^set-cookie: SESSION=')
  assert_match 'session cookie over HTTPS' '; Secure; HttpOnly; SameSite=Lax' "${cookie#*;}" &&
    assert_match 'the API over HTTPS with that cookie' '"username":"trader"' \
      "$(curl -s -m 10 --cacert "$ca" -b "$jar" "$secure/api/v1/me")" || return 1
  # Both event streams' routes over HTTP/2, asked from the web container, whose curl speaks HTTP/2 where Windows' own
  # does not, so both gate scripts check the same way. No market exists yet and the trader has no account until
  # funded, so each stream can only say so here; the account stream step checks the frames.
  session=$(printf '%s' "$cookie" | sed -E 's/^[^:]*: *(SESSION=[^;]*).*/\1/')
  answer=$(compose exec -T web curl -s -m 10 --http2 --cacert /etc/nginx/tls/tls.crt -H "Cookie: $session" \
    -w '\nHTTP/%{http_version} %{http_code}' https://localhost:8443/api/v1/account-events 2>&1 | tr -d '\r')
  assert_match 'account stream over HTTP/2, no account yet' '"code":"NO_TRADING_ACCOUNT"' "$answer" &&
    assert_match 'account stream answers over HTTP/2' '^HTTP/2 403$' "$answer" || return 1
  answer=$(compose exec -T web curl -s -m 10 --http2 --cacert /etc/nginx/tls/tls.crt -w '\nHTTP/%{http_version} %{http_code}' \
    'https://localhost:8443/api/v1/market-events?instrumentId=00000000-0000-0000-0000-000000000001' 2>&1 | tr -d '\r')
  assert_match 'market stream over HTTP/2, no market yet' '"code":"INSTRUMENT_NOT_FOUND"' "$answer" &&
    assert_match 'market stream answers over HTTP/2' '^HTTP/2 404$' "$answer" || return 1
  # Failed sign-ins are limited per username: five guesses for a name that doesn't exist, then the sixth waits. The
  # address's own budget is used too, and refills within a minute.
  local guess
  for guess in 1 2 3 4 5 6; do
    rm -f "$jar"
    token=$(curl -s -b "$jar" -c "$jar" "$base/api/v1/auth/csrf" | sed -E 's/.*"token":"([^"]+)".*/\1/')
    answer=$(curl -s -o /dev/null -D - -w '%{http_code}' -b "$jar" -c "$jar" -H "X-CSRF-TOKEN: $token" \
      -H 'Content-Type: application/json' -d "{\"username\":\"limit-probe\",\"password\":\"guess-$guess\"}" \
      "$base/api/v1/auth/login" | tr -d '\r')
  done
  assert_match 'the sixth guess waits' '^Retry-After: [0-9]+$' "$answer" &&
    assert_match 'the sixth guess is refused' '429$' "$answer" || return 1
  # Every published port is bound to localhost; only the proxy is meant to be reached, and only from this machine.
  compose config --format json > "$run_dir/compose-config.json" || return 1
  ports=$(uv run --project simulator --frozen python - "$run_dir/compose-config.json" <<'EOF'
import json, sys
services = json.load(open(sys.argv[1], encoding='utf-8'))['services']
print(' '.join(f"{name}={port.get('host_ip', '*')}:{port.get('published')}"
               for name, service in sorted(services.items()) for port in service.get('ports', [])))
EOF
)
  note "published ports => $ports"
  assert_match 'some ports are published' '=' "$ports" || return 1
  printf '%s\n' $ports | grep -v '=127\.0\.0\.1:' | grep -q . &&
    { fail "published beyond localhost: $(printf '%s\n' $ports | grep -v '=127\.0\.0\.1:' | tr '\n' ' ')"; return 1; }
  return 0
}

restore_rehearsal() {
  # A backup, one more trade after it, then a restore. Execution must be back at the backup exactly, so the extra
  # trade is gone, and Market Data and the candles must rebuild from the republished history to match it again, both
  # simulations' history.
  # Paths relative to the repository: the scripts hand them to Docker unconverted, which on Windows means as typed.
  local backup=runtime/compat-gate/backup gate_env=runtime/compat-gate/gate.env
  local trader="$run_dir/restore-trader.txt" counterparty="$run_dir/restore-counterparty.txt"
  local at_backup bought
  rm -rf "$backup"
  bash scripts/backup.sh --project mse-gate --env-file "$gate_env" --to "$backup" >> "$log" 2>&1 ||
    { fail 'the backup failed'; return 1; }
  # Both simulations' trades, the closed one's too: a restore republishes every simulation's history.
  at_backup=$(every_nova_totals)
  note "at the backup => $at_backup"
  api_login "$trader" trader "$trader_password" &&
    api_login "$counterparty" counterparty "$counterparty_password" || return 1
  assert_equal 'the counterparty offers one share' 201 \
    "$(status_of "$(api_command "$counterparty" /orders "$(limit_order "$(nova)" SELL 87.80)")")" || return 1
  bought=$(api_command "$trader" /orders "$(limit_order "$(nova)" BUY 87.80)")
  assert_match 'a trade after the backup' '"state":"FILLED"' "$(body_of "$bought")" || return 1
  bash scripts/restore.sh "$backup" --project mse-gate --env-file "$gate_env" --yes >> "$log" 2>&1 ||
    { fail 'the restore failed'; return 1; }
  assert_equal "Execution back at the backup, every simulation's NOVA" "$at_backup" "$(every_nova_totals)" &&
    caught_up || return 1
  # The book's minutes come back from the republished snapshots, and none from after the backup is left: the newest
  # minute ends at the market's sequence, which a minute kept from the extra trade would pass.
  local minutes="SELECT (SELECT max(last_sequence) FROM spread_minute WHERE instrument_id = '$(nova)')
    = (SELECT source_command_sequence FROM market_snapshot WHERE instrument_id = '$(nova)')"
  minutes_match() { [ "$(market_data_sql "$minutes")" = t ]; }
  retry 15 minutes_match
  assert_equal "NOVA's minutes end at its market" t "$(market_data_sql "$minutes")"
}

account_stream() {
  # Through the proxy, as a browser would: the trader's stream opens with a frame, and an order placed and cancelled
  # far below the market is heard at its own command sequence. Proves the route and that nothing buffers the frames.
  # Then both streams over HTTPS and HTTP/2.
  local trader="$run_dir/stream-trader.txt" out="$run_dir/account-stream.txt" placed order sequence reader
  local session name path stream
  api_login "$trader" trader "$trader_password" || return 1
  curl -s -N -m 6 -b "$trader" -H 'Accept: text/event-stream' "$api/account-events" > "$out" 2>/dev/null &
  reader=$!
  sleep 1
  placed=$(api_command "$trader" /orders "$(limit_order "$(nova)" BUY 1.00)")
  assert_equal 'a resting buy far below the market' 201 "$(status_of "$placed")" || { kill "$reader"; return 1; }
  sequence=$(body_of "$placed" | sed -nE 's/.*"commandSequence":"([0-9]+)".*/\1/p')
  order=$(body_of "$placed" | sed -nE 's/.*"orderId":"([0-9a-f-]{36})".*/\1/p')
  assert_equal 'cancelled again' 200 "$(status_of "$(api_command "$trader" "/orders/$order/cancel")")" ||
    { kill "$reader"; return 1; }
  wait "$reader"
  note "stream => $(tr '\r\n' '  ' < "$out")"
  assert_match 'a frame on connecting' 'event:account' "$(cat "$out")" &&
    assert_match "a frame at the order's sequence $sequence" "\"accountVersion\":\"$sequence\"" "$(cat "$out")" ||
    return 1
  # From the web container, whose curl speaks HTTP/2 where Windows' own does not. Each stream's first frame comes
  # within the three seconds, long before a heartbeat, so nothing on the way holds frames back.
  session=$(awk '$6 == "SESSION" { print "SESSION=" $7 }' "$trader")
  for name in account market; do
    path="/api/v1/$name-events"
    [ "$name" = market ] && path="$path?instrumentId=$(nova)"
    stream=$(compose exec -T web curl -s -N -m 3 --http2 --cacert /etc/nginx/tls/tls.crt -D - -H "Cookie: $session" \
      -H 'Accept: text/event-stream' "https://localhost:8443$path" 2>&1 | tr -d '\r')
    assert_match "$name stream over HTTP/2" '^HTTP/2 200' "$stream" &&
      assert_match "$name stream is an event stream" '^content-type: text/event-stream' "$stream" &&
      assert_match "$name stream's first frame over HTTP/2" "event:$name" "$stream" || return 1
  done
}

kafka_outage() {
  # With Kafka down, both services stay ready and people still trade: the counterparty sells to the trader, the trader
  # places and cancels, and balances read as usual. The public feed says it is stale, and its tape stops short of the
  # new trade while the outbox holds the events. Once Kafka is back, the outbox drains, the tape and its totals match
  # Execution's trades exactly, the feed is live again, and the candles catch up and reconcile.
  local trader="$run_dir/outage-trader.txt" counterparty="$run_dir/outage-counterparty.txt" sold bought trade
  api_login "$trader" trader "$trader_password" &&
    api_login "$counterparty" counterparty "$counterparty_password" || return 1
  compose stop kafka >> "$log" 2>&1 &&
    assert_match 'Execution readiness' '"status":"UP"' "$(readiness execution-service)" &&
    assert_match 'Market Data readiness' '"status":"UP"' "$(readiness market-data-service)" || return 1
  # A price no other order rests at, so the two orders can only meet each other.
  sold=$(api_command "$counterparty" /orders "$(limit_order "$(nova)" SELL 87.65)")
  assert_equal 'the counterparty offers one share' 201 "$(status_of "$sold")" || return 1
  bought=$(api_command "$trader" /orders "$(limit_order "$(nova)" BUY 87.65)")
  assert_equal 'the trader buys it' 201 "$(status_of "$bought")" &&
    assert_match 'filled' '"state":"FILLED"' "$(body_of "$bought")" || return 1
  trade=$(execution_sql "SELECT max(trade_sequence) FROM trades WHERE instrument_id = '$(nova)'")
  trader_round_trip "$trader" || return 1
  retry 20 feed_is STALE || { fail "public feed is '$(feed_state)' with Kafka down"; return 1; }
  [ "$(published)" -lt "$trade" ] || { fail "public tape reached trade $trade with Kafka down"; return 1; }
  assert_match 'unpublished events in the outbox' '^[1-9][0-9]*$' "$(outbox_pending)" || return 1

  compose start kafka >> "$log" 2>&1 &&
    compose up -d --no-deps --wait --wait-timeout 180 kafka >> "$log" 2>&1 || return 1
  retry 60 outbox_drained || { fail "outbox still holds $(outbox_pending) events"; return 1; }
  retry 60 tape_reaches "$trade" || { fail "public tape at '$(published)', trade at $trade"; return 1; }
  retry 30 feed_is LIVE || { fail "public feed is '$(feed_state)' after Kafka returned"; return 1; }
  # The tape comes from market snapshots; public_trade from the trade topic's own consumer, which can be a moment behind.
  retry 30 totals_match
  assert_equal "NOVA's public trades: count, shares, notional, last sequence" \
    "$(execution_sql "$totals FROM trades WHERE instrument_id = '$(nova)'")" \
    "$(market_data_sql "$totals FROM public_trade WHERE instrument_id = '$(nova)'")" || return 1
  retry 120 candles_current "$(nova)" ||
    { fail "candles still '$(trades_behind "$(nova)")' trades behind after Kafka returned"; return 1; }
  reconciled
}

teardown() {
  if [ "${1:-}" = "--keep-stack" ]; then
    echo 'Stack kept: docker compose -p mse-gate'
  else
    compose down -v --remove-orphans > "$run_dir/teardown.log" 2>&1
  fi
}

status=0
step 'Toolchain versions' toolchain &&
  step 'Maven verify: services, contracts, Flink on JDK 17' maven_verify &&
  step 'Frontend: npm ci, API contract, typecheck, lint, test, build' frontend &&
  step 'Simulator: frozen uv sync, ruff, pytest' simulator &&
  step 'Compose: clean stack builds and turns healthy' stack_up &&
  step 'Runtimes: Oracle JDK 25 services, Flink JDK 17' runtimes &&
  step 'Security: no secrets, nothing fixable here in dependencies or images' security_scan &&
  step 'Kafka topics: partitions and retention' kafka_topics &&
  step 'Migrations: each service owns its own history' migrations &&
  step 'Database isolation: cross-service access denied' isolation &&
  step 'Proxy: routes by path to the owning service' proxy_routes &&
  step 'Login: session and CSRF through the proxy' login_flow &&
  step 'Security: HTTPS, headers, the Secure cookie, localhost ports' security_surface &&
  step 'Independence: each service survives the other stopping' independence &&
  step 'Browser: trading, halt, resume, bot runs and every screen' browser_flow &&
  step 'Bot tokens: owner-only files, and the simulator control token' bot_tokens &&
  step 'Bots: the simulator trades and the tape shows it' bot_trading &&
  step 'Account stream: a trader hears their own changes through the proxy' account_stream &&
  step 'Avro: JDK 25 > Kafka > Flink JDK 17 > Kafka > JDK 25' avro_pipeline &&
  step 'Analytics: a JobManager restart resumes from its checkpoint' flink_restart &&
  step 'Candles: Market Data stores and serves the bars' projected_candles &&
  step 'Reconciliation: candles match the trade export exactly' reconciled_candles &&
  step 'Dashboard: Grafana loads it and every query works' dashboard &&
  step 'Flink outage: trading goes on, candles catch up' flink_outage &&
  step 'Close and start again: history kept, a new market trades' close_and_start &&
  step 'Kafka outage: people trade, the feed catches up' kafka_outage &&
  step 'Crash: Execution killed mid-trading restarts and reconciles' crash_recovery &&
  step 'Rebuild: Market Data rebuilt from Kafka matches exactly' projection_rebuild &&
  step 'Retry: a refused projection write is retried, not lost' projection_retry &&
  step 'Restore: a backup restored, and everything derived rebuilt to match' restore_rehearsal ||
  status=1

teardown "${1:-}"
if [ "$status" -ne 0 ]; then
  echo 'COMPATIBILITY GATE: FAILED'
  exit 1
fi
echo 'COMPATIBILITY GATE: PASSED'
