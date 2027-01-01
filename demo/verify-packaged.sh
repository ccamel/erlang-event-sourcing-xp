#!/bin/sh
# Run the PostgreSQL-backed tests and smoke the packaged release.
set -eu

container=$(docker run -d --rm \
    -e POSTGRES_DB=es_xp \
    -e POSTGRES_USER=es_xp \
    -e POSTGRES_PASSWORD=es_xp \
    -p 127.0.0.1::5432 \
    postgres:17.5-alpine)
cleanup() { docker rm -f "$container" >/dev/null 2>&1 || :; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

attempt=0
until docker exec "$container" pg_isready -U es_xp -d es_xp >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 60 ]; then
        echo 'PostgreSQL did not become ready within 60 seconds' >&2
        exit 1
    fi
    sleep 1
done

port=$(docker port "$container" 5432/tcp)
export ERL_FLAGS='-enable-feature all'
export ES_POSTGRES_TEST_HOST=127.0.0.1 ES_POSTGRES_TEST_PORT="${port##*:}"
export ES_POSTGRES_TEST_DATABASE=es_xp ES_POSTGRES_TEST_USERNAME=es_xp
export ES_POSTGRES_TEST_PASSWORD=es_xp
ES_POSTGRES_TEST=true rebar3 eunit --cover
rebar3 as prod release
just smoke-packaged
