#!/bin/sh
# Smoke an already-built release with disposable ETS storage. Optionally pass a
# Docker image built from demo/Dockerfile's guest stage as the second argument.
set -eu

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
release=${1:-"$root/_build/prod/rel/es_xp"}
case $release in /*) ;; *) release="$PWD/$release" ;; esac
runner="$release/bin/es_xp"
if [ ! -x "$runner" ]; then
    printf 'Release executable not found: %s\n' "$runner" >&2
    exit 1
fi
command -v curl >/dev/null
command -v jq >/dev/null
work=$(mktemp -d "${TMPDIR:-/tmp}/es-xp-smoke.XXXXXX")
pid=
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cat >"$work/sys.config" <<'EOF'
[
 {es_kernel, [{event_store, es_store_ets}, {snapshot_store, es_store_ets}]},
 {es_xp, [{http_port, 0}]}
].
EOF
cat >"$work/vm.args" <<EOF
-sname es_xp_smoke_$$
-setcookie es_xp_smoke_$$
+S 2:2
EOF
export RELX_CONFIG_PATH="$work/sys.config" VMARGS_PATH="$work/vm.args"
export ERL_FLAGS="-enable-feature all" PORT=0 RELX_RPC_TIMEOUT=2
# Even an accidentally selected PostgreSQL backend must not reach a journal.
export ES_POSTGRES_HOST=127.0.0.1 ES_POSTGRES_PORT=1
export ES_POSTGRES_DATABASE=es_xp_smoke ES_POSTGRES_USERNAME=es_xp_smoke
export ES_POSTGRES_PASSWORD=es_xp_smoke
export HOME="$work" ERL_CRASH_DUMP="$work/erl_crash.dump"
"$runner" foreground >"$work/release.log" 2>&1 &
pid=$!

port=
attempt=0
while [ "$attempt" -lt 60 ]; do
    result=$("$runner" eval 'ranch:get_port(es_xp_http_listener).' 2>/dev/null || :)
    port=$(printf '%s\n' "$result" | sed -n '/^[0-9][0-9]*$/p')
    [ -z "$port" ] || break
    attempt=$((attempt + 1))
    sleep 1
done
if [ -z "$port" ]; then
    cat "$work/release.log" >&2
    echo 'Release did not become ready' >&2
    exit 1
fi
base="http://127.0.0.1:$port"
curl --fail --silent --show-error "$base/healthz" | jq -e '.status == "ok"' >/dev/null
response=$(curl --fail --silent --show-error -H 'content-type: application/json' \
    -d '{"amount":100}' "$base/api/accounts/smoke/deposit")
status=0
if ! printf '%s' "$response" | jq -e '.ok == true and .outcome == "committed" and .revision == 1' >/dev/null; then
    printf 'Unexpected command response: %s\n' "$response" >&2
    status=1
fi

# Projection delivery is asynchronous; poll its observable state to a deadline.
attempt=0
while :; do
    balance=$(curl --fail --silent --show-error "$base/api/accounts/smoke")
    if printf '%s' "$balance" | jq -e '.id == "smoke" and .balance == 100 and (.position | type == "number")' >/dev/null; then
        break
    fi
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 60 ]; then
        printf 'Projection did not catch up: %s\n' "$balance" >&2
        exit 1
    fi
    sleep 1
done
printf 'Release projected balance passed (isolated ETS).\n'

if [ "$#" -ge 2 ]; then
    image=$2
    docker run --rm --network none --entrypoint /bin/sh "$image" -ec '
        cd /opt/es-xp
        export ERL_LIBS="$PWD/lib" ERL_FLAGS="-enable-feature all" PORT=0
        erl +S 1:1 +SDcpu 1 +SDio 1 +A 1 -noshell -config sys -eval '\''
            {ok, _} = application:ensure_all_started([es_store_ets, es_xp]),
            C = es_contract_command:new(deposit, 1, #{amount => 100}),
            E = es_contract_command_envelope:new({bank_account, <<"smoke">>}, C),
            {committed, 1} = es_kernel:dispatch(E),
            already_committed = es_kernel:dispatch(E),
            {ok, {_, Runner, worker, _}} =
                supervisor:which_child(es_xp_sup, bank_account_balance_projection),
            Runner ! tick,
            _ = sys:get_state(Runner),
            {ok, 100, Position} = es_xp_balance_view:balance(<<"smoke">>),
            true = is_integer(Position),
            halt(0). '\''
    '
    printf 'Guest command, duplicate and projected balance passed (isolated ETS).\n'
else
    printf 'Guest not checked: pass a built guest-stage Docker image as argument 2.\n'
fi
exit "$status"
