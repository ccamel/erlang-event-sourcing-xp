---
name: conventional-commits
description: >-
  Plan, create and review commits following this repository's
  Conventional Commits conventions. Use before implementing any
  change that modifies tracked files, throughout implementation,
  and when splitting, preparing or reviewing commits.
---

# Conventional commits

Use `type(scope): subject` in English, with a lowercase scope and an imperative subject without a final period. Start the subject in lowercase unless conventional spelling requires otherwise. Keep the header within 100 characters.

Choose the type for the change's effect, not its files:

- `feat`: reserve for a new capability available to library consumers. A new developer command, benchmark, example or demo is not a library feature.
- `fix`: bug fix; `perf`: performance improvement.
- `refactor`: behavior-preserving restructuring; `test`: tests; `docs`: documentation; `style`: formatting only.
- `build`: build system, tooling, or dependency changes; `ci`: CI configuration; `chore`: maintenance that does not fit another type.

Choose one scope matching the primary affected area:

- `contract`: shared domain, runtime and storage contracts, including the planned `es_contract` OTP application.
- `kernel`: execution, orchestration and lifecycle; `runtime`: runtime abstraction and integration; `runtime_wasm`: the WASM runtime implementation.
- `projection`, `store`, `store_ets`, `store_file`, `store_mnesia`, `store_postgres`: projections, storage abstraction and individual backends. `store_postgres` corresponds to `apps/es_store_postgres`.
- Only these library scopes allow `feat`. Check the consumer-facing effect even when the scope permits it.
- `xp`, `demo`: example application and browser demo (all types except `feat`).
- `bench`: use `test(bench)` for benchmark infrastructure, workloads, measurements and verification; `build(bench)` for integration with development tooling such as rebar3 and just; `docs(bench)` for instructions and performance reports. Use this scope rather than the scope of the library being measured.
- `readme`: README documentation (`docs`).
- `deps`, `deps-dev`: production and development dependencies (`build`).
- `docker`, `just`, `nix`: build and development tooling (`build` or `chore`).
- `workflow`, `dependabot`: CI workflows and Dependabot (`ci` or `build`).
- `project`, `script`: repository-wide configuration and scripts (`build`, `ci`, `chore`, `docs`, `refactor`, `fix`, or `test`).
- `skills`: agent skills (`chore`, `docs`, `fix`, or `test`).
- `commitlint`: commit convention and lint tooling (`build`, `ci`, `chore`, `docs`, `fix`, or `test`).
- `release`: release automation (`chore`, `build`, `ci`, or `fix`).

The repository's `commitlint.config.mjs` is the executable authority for permitted combinations. Extend both it and this skill when a genuinely new area requires a scope; do not invent one just for a single commit. Git merge and revert messages retain commitlint's default exemptions.

## Commit boundaries

- Never edit `CHANGELOG.md` manually or add an Unreleased section; the release process owns and generates the changelog.
- Plan boundaries before implementing a substantial change. Organize each commit around a single independently reviewable intent; prefer small, cohesive commits over implementation milestones.
- Keep the repository buildable and existing tests passing after each commit whenever possible. Include tests covering introduced behavior in the same commit.
- Separate unrelated formatting, renaming and mechanical changes. Keep contract changes and their required adaptations together when separating them would break the build.
- Never accumulate unrelated changes into a final catch-all commit.
- Implement one coherent change at a time.
- Verify and commit each completed change without waiting for an explicit request, unless the user instructs otherwise.
- Commit each completed change before starting the next.
- A file may legitimately appear in several successive commits.
- Never defer commit organization until the end of a task.
- Review the staged diff before every commit.
- Preserve unrelated working tree changes.
- Respect Git identity, signing configuration and hooks.
- Never bypass hooks or disable commit signing.

## Message quality

- Describe the specific effect using precise domain vocabulary. Keep the subject meaningful on its own in `git log`.
- Avoid vague subjects such as “improve handling”, “update logic”, “address feedback”, or “apply changes”.
- Preserve the conventional spelling of technical identifiers, acronyms and proper nouns.
- Never reference a plan, conversation, agent, prompt or temporary design document as the sole explanation.

## Commit body

Use a body when the reason, tradeoff, invariant, or consequences are not clear from the subject or diff. Explain why the change is necessary and the relevant design decision or operational impact, not a list of changed files. Separate the body from the header with a blank line and wrap prose at about 72 columns.

## Breaking changes

Use both `!` after the scope and a `BREAKING CHANGE:` footer explaining the incompatibility and migration. Breaking changes include removing or incompatibly changing a public function, a required behaviour callback, an envelope, a persistence format, a public operational guarantee, or configuration. Changes to public contracts are not limited to Erlang signatures.

Semantic-release treats `feat` as minor and `fix`/`perf` as patch; breaking changes are major. Its additional release rules are in `.releaserc.yml`: notably `refactor`, `style`, `ci`, `chore`, and `docs` produce patches, as do `build(deps)` and `build(deps-dev)`. Do not disguise a change's type to influence the release.

Before committing, check proposed messages against the configuration. `just lint-commits` checks the latest commit; commitlint can also validate a message from standard input with `npx --yes --package @commitlint/cli@19.8.1 commitlint`.
