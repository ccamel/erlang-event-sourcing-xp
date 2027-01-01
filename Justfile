# List available recipes.
default:
    @just --list

# Compile all Erlang applications.
[group('build')]
build-erlang:
    rebar3 compile

# Build the production Docker image with an optional tag.
[group('build')]
build-docker tag='es-xp:local':
    docker build --tag {{quote(tag)}} .

# Validate the Docker Compose configuration.
[group('build')]
check-compose:
    docker compose config --quiet

# Build the browser playground (requires Docker with linux/arm64 support).
[group('build')]
build-demo:
    ./demo/build.sh

# Start the Docker Compose project.
[group('demo')]
docker-up:
    docker compose up --build

# Serve the built playground locally and open it in the browser.
[group('demo')]
demo-serve port='4179':
    http-server _build/browser-demo -a 127.0.0.1 -p {{quote(port)}} -c-1 -o

# Smoke an existing release and, optionally, a built guest image.
[group('demo')]
smoke-packaged release='_build/prod/rel/es_xp' guest_image='':
    ./demo/smoke-packaged.sh {{quote(release)}} {{if guest_image == '' { '' } else { quote(guest_image) }}}

# Run PostgreSQL-backed tests and smoke a production release.
[group('demo')]
verify-packaged:
    ./demo/verify-packaged.sh

# Characterize an Event Store (see bench-list).
[group('bench')]
bench-store backend scenario='all' profile='standard':
    @just _bench {{quote(backend)}} {{quote(scenario)}} {{quote(profile)}}

# Characterize all Event Stores.
[group('bench')]
bench-store-all profile='standard':
    @just _bench all all {{quote(profile)}}

# List backends, scenarios and execution profiles.
[group('bench')]
bench-list:
    @just _bench list

# Draft a benchmark report from explicitly selected JSON results using Copilot.
[group('bench')]
bench-report source:
    @escript bench/report.escript {{quote(source)}}

_bench action scenario='' profile='':
    @rebar3 as bench compile
    @erl -noshell -pa _build/bench/lib/*/ebin _build/bench/extras/bench -s bench_cli main -extra {{quote(action)}} {{if scenario == '' { '' } else { quote(scenario) + ' ' + quote(profile) }}}

# Run EUnit tests (set ES_POSTGRES_TEST=true to include PostgreSQL).
[group('test')]
test-erlang:
    rebar3 eunit

# Run EUnit tests with coverage enabled.
[group('test')]
test-erlang-cover:
    rebar3 eunit --cover

# Generate covertool reports from the latest covered test run.
[group('test')]
coverage-erlang:
    rebar3 covertool generate

# Update the Dialyzer PLT and run type analysis.
[group('check')]
check-erlang-types:
    rebar3 dialyzer --update-plt || true
    rebar3 dialyzer

# Generate project documentation.
[group('build')]
build-docs:
    rebar3 ex_doc

# Format Erlang sources.
[group('format')]
fmt-erlang:
    rebar3 fmt

# Fix Markdown using the same exclusions as the Markdown lint.
[group('format')]
fmt-markdown:
    git ls-files -z --cached --others --exclude-standard -- '*.md' ':!:CHANGELOG.md' ':!:docs/**' | xargs -0 markdownlint-cli2 --fix

# Format tracked Nix files.
[group('format')]
fmt-nix:
    git ls-files -z '*.nix' | xargs -0 nixfmt

# Format Erlang, Markdown and Nix files.
[group('format')]
fmt: fmt-erlang fmt-markdown fmt-nix

# Update the generated demo block in README.md.
[group('format')]
sync-readme:
    escript .github/scripts/sync_readme.escript

# Lint Erlang sources.
[group('lint')]
lint-erlang:
    rebar3 lint

# Check Erlang formatting.
[group('lint')]
lint-erlang-format:
    rebar3 fmt --check

# Lint Markdown, excluding generated documentation and the changelog.
[group('lint')]
lint-markdown:
    git ls-files -z --cached --others --exclude-standard -- '*.md' ':!:CHANGELOG.md' ':!:docs/**' | xargs -0 markdownlint-cli2

# Lint YAML files.
[group('lint')]
lint-yaml:
    git ls-files -z --cached --others --exclude-standard -- '*.yml' '*.yaml' | xargs -0 yamllint

# Lint GitHub Actions workflows.
[group('lint')]
lint-github-actions:
    actionlint

# Lint the production Dockerfile.
[group('lint')]
lint-dockerfile:
    hadolint Dockerfile

# Check tracked Nix file formatting.
[group('lint')]
lint-nix-format:
    git ls-files -z '*.nix' | xargs -0 nixfmt --check

# Check Nix files with Statix.
[group('lint')]
lint-nix-statix:
    statix check .

# Check Nix files with Deadnix.
[group('lint')]
lint-nix-deadnix:
    deadnix --fail .

# Run all Nix static checks.
[group('lint')]
lint-nix: lint-nix-format lint-nix-statix lint-nix-deadnix

# Check the flake on all systems and reject warnings.
[group('check')]
check-nix:
    #!/usr/bin/env bash
    set -euo pipefail
    log=$(mktemp)
    trap 'rm -f "$log"' EXIT
    nix flake check --all-systems --show-trace --print-build-logs --option warn-dirty false 2>&1 | tee "$log"
    if grep -Ei '(^|[^[:alpha:]])warning:' "$log"; then
        echo 'Nix emitted one or more warnings' >&2
        exit 1
    fi

# Validate agent skills with skills-ref and skill-check.
[group('lint')]
lint-skills:
    for dir in .agents/skills/*/; do uv tool run --from 'git+https://github.com/agentskills/agentskills.git#subdirectory=skills-ref' skills-ref validate "$dir" || exit; done
    npx --yes skill-check check --no-security-scan .agents/skills

# Check spelling.
[group('lint')]
lint-typos:
    codespell --config .codespellrc

# Check the generated README block without changing the working tree.
[group('lint')]
lint-readme:
    #!/usr/bin/env bash
    set -euo pipefail
    readme=$(mktemp)
    trap 'rm -f "$readme"' EXIT
    cp README.md "$readme"
    escript .github/scripts/sync_readme.escript "$readme" apps/es_xp/examples/demo_bank.script
    if ! diff -u README.md "$readme"; then
        echo 'README.md is out of sync; run just sync-readme' >&2
        exit 1
    fi

# Check the latest commit, or the explicit range FROM..TO (TO defaults to HEAD).
[group('lint')]
lint-commits from='' to='HEAD':
    npx --yes --package @commitlint/cli@19.8.1 commitlint {{if from == '' { '--last' } else { '--from ' + quote(from) + ' --to ' + quote(to) }}} --verbose

# Run static checks; commit history is checked separately.
[group('lint')]
lint: lint-erlang lint-erlang-format lint-markdown lint-yaml lint-github-actions lint-dockerfile lint-nix lint-skills lint-typos lint-readme

# Run the complete covered test suite against an isolated PostgreSQL container.
_test-postgres:
    #!/usr/bin/env bash
    set -euo pipefail
    container=$(docker run -d --rm -e POSTGRES_DB=es_xp -e POSTGRES_USER=es_xp -e POSTGRES_PASSWORD=es_xp -p 127.0.0.1::5432 postgres:17.5-alpine)
    trap 'docker rm -f "$container" >/dev/null 2>&1 || :' EXIT
    for attempt in {1..60}; do
        if docker exec "$container" pg_isready -U es_xp -d es_xp >/dev/null 2>&1; then
            break
        fi
        if [ "$attempt" -eq 60 ]; then
            echo 'PostgreSQL did not become ready within 60 seconds' >&2
            exit 1
        fi
        sleep 1
    done
    port=$(docker port "$container" 5432/tcp)
    export ERL_FLAGS='-enable-feature all'
    export ES_POSTGRES_TEST=true ES_POSTGRES_TEST_HOST=127.0.0.1 ES_POSTGRES_TEST_PORT="${port##*:}"
    export ES_POSTGRES_TEST_DATABASE=es_xp ES_POSTGRES_TEST_USERNAME=es_xp ES_POSTGRES_TEST_PASSWORD=es_xp
    just test-erlang-cover
    just coverage-erlang

# Run static checks, Compose and flake checks, type analysis, docs and covered PostgreSQL tests.
[group('check')]
check: lint check-compose check-nix check-erlang-types build-docs _test-postgres
