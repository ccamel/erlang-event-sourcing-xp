#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
just=$(command -v just)
escript_dir=$(dirname "$(command -v escript)")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/project/bench" "$tmp/bin" "$tmp/empty"
cp "$root/Justfile" "$tmp/project/Justfile"
cp "$root/bench/report.escript" "$root/bench/report-prompt.txt" "$root/bench/README.md" "$tmp/project/bench/"
ln -s "$root/bench/baseline" "$tmp/project/bench/archives"
export PATH="$tmp/bin:$PATH" FAKE_CALLS="$tmp/calls" FAKE_PROMPT="$tmp/prompt" FAKE_ARGS="$tmp/args"
cd "$tmp/project"
printf 'original baseline\n' > bench/BASELINE.md
cp bench/BASELINE.md "$tmp/original"
cat > bench/input.json <<'JSON'
{"environment":{"timestamp":"2026-01-01T00:00:00Z","git_sha":"0123456789abcdef0123456789abcdef01234567","dirty":false,"os":"test","architecture":"test","otp":"29","erts":"17"},"overrides":{},"cases":[{"config":{"backend":"ets","scenario":"append","profile":"smoke","op":"append","variant":"sequential","history":0,"payload":100,"streams":1,"batch":1,"page":100,"seed":1729,"writers":1,"readers":0,"warmup_ms":0,"repetitions":1,"operations":1},"status":"ok","summary":{"append":{"successful_s":12.5,"min_s":12.5,"max_s":12.5,"events_s":12.5,"attempts_s":12.5,"conflicts":0}},"trials":[{"status":"ok","verified":{},"failures":[],"rates":{"append":{"attempts":1,"successful":1,"successful_s":12.5,"conflicts":0,"duplicates":0,"uncertain":0,"errors":0}},"latency":[{"operation":"append","outcome":"success","n":1,"bins_ns":[[42,1]],"min_ns":42,"median_ns":42,"p95_ns":42,"p99_ns":42,"max_ns":42}]}]}]}
JSON
cat > "$tmp/bin/copilot" <<'SH'
#!/usr/bin/env bash
set -eu
printf 'called\n' >> "$FAKE_CALLS"
printf '%s\n' "$@" > "$FAKE_ARGS"
cat > "$FAKE_PROMPT"
case ${FAKE_MODE:-ok} in
  fail) echo 'simulated failure' >&2; exit 7 ;;
  empty) exit 0 ;;
  malformed) echo 'not a report'; exit 0 ;;
  changed) printf 'external edit\n' > bench/BASELINE.md ;;
esac
printf '## Observations\n\nMeasured evidence.\n\n## Interpretation and limitations\n\nLimited sample.\n\n## Open questions\n\nRepeat.\n'
SH
chmod +x "$tmp/bin/copilot"

run() { "$just" --quiet bench-report "$@"; }
fail() { if "$@" > "$tmp/out" 2>&1; then echo "Expected failure: $*" >&2; exit 1; fi; }
unchanged() { cmp "$tmp/original" bench/BASELINE.md; }
not_called() { test ! -e "$FAKE_CALLS"; }

# Validation and cancellation must not start an agent, even without an interactive TTY.
fail run bench/missing.json < /dev/null
fail run "$tmp/empty" < /dev/null
printf 'not json' > bench/invalid.json
fail run bench/invalid.json < /dev/null
printf 'not gzip' > bench/invalid.json.gz
fail run bench/invalid.json.gz < /dev/null
printf '{"environment":{},"overrides":{},"cases":[]}' > bench/invalid-structure.json
fail run bench/invalid-structure.json < /dev/null
sed 's/"summary":{"append":{[^}]*}}/"summary":{}/' bench/input.json > bench/invalid-summary.json
fail run bench/invalid-summary.json < /dev/null
sed 's/"rates":{"append":{[^}]*}}/"rates":{}/' bench/input.json > bench/invalid-rates.json
fail run bench/invalid-rates.json < /dev/null
for answer in n no '' maybe; do
    fail bash -c 'printf "%s\n" "$1" | "$2" --quiet bench-report bench/input.json' _ "$answer" "$just"
done
fail run bench/input.json < /dev/null
not_called
unchanged

# Explicit acceptance runs only the configured CLI with no tools or extra instructions.
if ! printf 'y\n' | run bench/input.json > "$tmp/out"; then cat "$tmp/out" >&2; exit 1; fi
test "$(wc -l < "$FAKE_CALLS" | tr -d ' ')" = 1
grep -q '^--available-tools=none$' "$FAKE_ARGS"
grep -q '^--no-custom-instructions$' "$FAKE_ARGS"
grep -q '^--disable-builtin-mcps$' "$FAKE_ARGS"
grep -q 'Selected benchmark data (JSON)' "$FAKE_PROMPT"
grep -q '"successful_s":12.5' "$FAKE_PROMPT"
if grep -q '"bins_ns"' "$FAKE_PROMPT"; then echo 'Histogram bins leaked into prompt' >&2; exit 1; fi
grep -q '^# Event Store baseline$' bench/BASELINE.md
grep -q '^## Sources$' bench/BASELINE.md
grep -q '^## Coverage$' bench/BASELINE.md
grep -q '1 successful, 0 skipped, 0 unavailable, 0 failed' bench/BASELINE.md
grep -q 'No cases selected for ets: concurrent_append' bench/BASELINE.md
grep -q '^## Observations$' bench/BASELINE.md
grep -q '0123456789abcdef0123456789abcdef01234567' bench/BASELINE.md
sha=$(shasum -a 256 bench/input.json | cut -d' ' -f1)
grep -q "$sha" bench/BASELINE.md

# Source paths are passed literally through just and preserved in provenance.
cp bench/input.json "bench/é ' source.json"
printf 'y\n' | run "bench/é ' source.json" > "$tmp/out"
grep -q "bench/é ' source.json" bench/BASELINE.md

# Errors and incomplete responses never replace the destination.
cp bench/BASELINE.md "$tmp/accepted"
for mode in fail empty malformed; do
    fail bash -c 'printf "y\n" | FAKE_MODE="$1" "$2" --quiet bench-report bench/input.json' _ "$mode" "$just"
    cmp "$tmp/accepted" bench/BASELINE.md
done
# An intervening edit is not overwritten.
fail bash -c 'printf "y\n" | FAKE_MODE=changed "$1" --quiet bench-report bench/input.json' _ "$just"
grep -q '^external edit$' bench/BASELINE.md

# A missing CLI fails before charging; a directory can include every archived gzip report.
fail env PATH="$escript_dir:/usr/bin:/bin" "$escript_dir/escript" bench/report.escript bench/input.json < /dev/null
if ! grep -q 'Copilot CLI not found' "$tmp/out"; then cat "$tmp/out" >&2; exit 1; fi
printf 'Y\n' | run bench/archives > "$tmp/out"
test "$(grep -c 'SHA-256' bench/BASELINE.md)" = 7
grep -q '"scenario":"global_replay"' "$FAKE_PROMPT"
grep -q '"status":"skipped"' "$FAKE_PROMPT"
grep -q '^- skipped:' bench/BASELINE.md
if find bench -maxdepth 1 -name '.report-*' | grep -q .; then echo 'Temporary report directory leaked' >&2; exit 1; fi
printf 'bench-report integration checks passed\n'
