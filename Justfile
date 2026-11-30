# List available recipes.
default:
    @just --list

# Compile all Erlang applications.
compile:
    rebar3 compile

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

# Run all EUnit tests.
test:
    rebar3 eunit

# Format Erlang sources.
fmt:
    rebar3 fmt

# Check Erlang formatting.
fmt-check:
    rebar3 fmt --check

# Run Erlang linting.
lint:
    rebar3 lint

# Run Dialyzer type analysis.
dialyzer:
    rebar3 dialyzer

# Generate project documentation.
docs:
    rebar3 ex_doc

# Run local Erlang verification.
check: lint dialyzer fmt-check test
