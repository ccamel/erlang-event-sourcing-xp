# List available recipes.
default:
    @just --list

# Compile all Erlang applications.
compile:
    rebar3 compile

# Characterize an Event Store (see bench-list).
bench-store backend scenario="all" profile="standard":
    @just _bench {{quote(backend)}} {{quote(scenario)}} {{quote(profile)}}

# Characterize all Event Stores.
bench-store-all profile="standard":
    @just _bench all all {{quote(profile)}}

# List backends, scenarios and execution profiles.
bench-list:
    @just _bench list

# Draft a benchmark report from explicitly selected JSON results using Copilot.
bench-report source:
    @escript bench/report.escript {{quote(source)}}

_bench action scenario="" profile="":
    @rebar3 as bench compile
    @erl -noshell -pa _build/bench/lib/*/ebin _build/bench/extras/bench -s bench_cli main -extra {{quote(action)}} {{if scenario == "" { "" } else { quote(scenario) + " " + quote(profile) }}}

# Build the production Docker image.
docker-build:
    docker build --tag es-xp:local .

# Start the Docker Compose project.
docker-up:
    docker compose up --build

# Build the browser playground (requires Docker with linux/arm64 support).
demo-build:
    ./demo/build.sh

# Serve the built playground locally and open it in the browser.
demo-serve port="4179":
    http-server _build/browser-demo -a 127.0.0.1 -p {{port}} -c-1 -o

# Smoke an existing release and, optionally, a built guest image.
smoke-packaged release="_build/prod/rel/es_xp" guest_image="":
    ./demo/smoke-packaged.sh {{quote(release)}} {{if guest_image == "" { "" } else { quote(guest_image) }}}

# Run PostgreSQL-backed tests and smoke a production release.
verify-packaged:
    ./demo/verify-packaged.sh

# Run all EUnit tests.
test:
    rebar3 eunit

# Format Erlang sources.
fmt:
    rebar3 fmt

# Check Erlang formatting.
fmt-check:
    rebar3 fmt --check

# Run all lint checks.
lint: lint-erlang lint-commits lint-typos

# Run Erlang linting.
lint-erlang:
    rebar3 lint

# Check the latest commit message.
lint-commits:
    npx --yes --package @commitlint/cli@19.8.1 commitlint --last --verbose

# Check spelling.
lint-typos:
    codespell --config .codespellrc

# Run Dialyzer type analysis.
dialyzer:
    rebar3 dialyzer

# Generate project documentation.
docs:
    rebar3 ex_doc

# Run local verification.
check: lint dialyzer fmt-check test
