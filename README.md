# erlang-event-sourcing-xp

> 🧪 Experimenting with Event Sourcing in Erlang using _pure functional_ principles, [gen_server](https://www.erlang.org/doc/apps/stdlib/gen_server.html)-based aggregates, and _pluggable_ Event Store backends.

**[Boot the experiment](https://ccamel.github.io/erlang-event-sourcing-xp/)**

A real Linux kernel. A real Erlang node. An interactive shell, live OTP logs, and Observer. All running inside your browser, powered by [unkernel](https://github.com/pithings/unkernel).

[![Powered by unkernel](https://img.shields.io/badge/powered%20by-unkernel-4b6bfb?style=for-the-badge)](https://github.com/pithings/unkernel)

[![erlang](https://img.shields.io/badge/29-blue.svg?style=for-the-badge&logo=erlang&logoColor=a90533&label=Erlang&labelColor=white)](https://www.erlang.org/)
[![lint-erlang](https://img.shields.io/github/actions/workflow/status/ccamel/erlang-event-sourcing-xp/lint-erlang.yml?label=lint-erlang&style=for-the-badge&logo=github)](https://github.com/ccamel/erlang-event-sourcing-xp/actions/workflows/lint-erlang.yml)
[![build-erlang](https://img.shields.io/github/actions/workflow/status/ccamel/erlang-event-sourcing-xp/build-erlang.yml?label=build-erlang&style=for-the-badge&logo=github)](https://github.com/ccamel/erlang-event-sourcing-xp/actions/workflows/build-erlang.yml)
[![test-erlang](https://img.shields.io/github/actions/workflow/status/ccamel/erlang-event-sourcing-xp/test-erlang.yml?label=test-erlang&style=for-the-badge&logo=github)](https://github.com/ccamel/erlang-event-sourcing-xp/actions/workflows/test-erlang.yml)
[![codecov](https://img.shields.io/codecov/c/github/ccamel/erlang-event-sourcing-xp?style=for-the-badge&token=O3FJO5QDCA&logo=codecov)](https://codecov.io/gh/ccamel/erlang-event-sourcing-xp)

[![release](https://img.shields.io/github/release/ccamel/erlang-event-sourcing-xp.svg?style=for-the-badge)](https://github.com/ccamel/erlang-event-sourcing-xp/releases)
[![semantic-release](https://img.shields.io/badge/%20%20%F0%9F%93%A6%F0%9F%9A%80-semantic--release-e10079.svg?style=for-the-badge)](https://github.com/semantic-release/semantic-release)
[![Built with Nix](https://img.shields.io/badge/Built_With-Nix-5277C3.svg?style=for-the-badge&logo=nixos&logoColor=white)](https://nixos.org/)
[![license](https://img.shields.io/badge/license-New%20BSD-blue.svg?style=for-the-badge)](https://github.com/ccamel/erlang-event-sourcing-xp/blob/main/LICENSE)

## About

I've always found something deeply compelling in both [Erlang/OTP][Erlang] and [Event Sourcing]. To me, the _Actor Model_ and _Event Sourcing_ are a natural fit: autonomous processes, immutable facts, and state as a consequence of history.

This project is an ongoing exploration of that convergence. A playground for architectural ideas, a place to challenge assumptions, and an excuse to indulge my fondness for [Erlang].

[Erlang]: https://www.erlang.org/
[Event Sourcing]: https://learn.microsoft.com/en-us/azure/architecture/patterns/event-sourcing

## Features

- **Actor-based aggregates**. Each active aggregate runs in its own
  Erlang process, with serialized command execution, automatic
  passivation and on-demand reconstruction.
- **Versioned domain messages**. Commands and events carry explicit
  schema versions. Historical events are upcast during replay,
  independently of their original execution runtime.
- **Explicit command outcomes**. Distinguish confirmed commits,
  duplicates, business rejections, technical failures and uncertain
  execution outcomes.
- **Persistent command deduplication**. Retrying a productive command
  with the same identity cannot publish a second batch in its stream.
- **Atomic event publication**. Optimistic concurrency control,
  contiguous stream sequences and a stable global publication order.
- **Bounded replay**. Reconstruct aggregates and advance projections
  against fixed journal horizons, even during concurrent publication.
- **Pluggable storage**. ETS, file, Mnesia and PostgreSQL backends
  share a common contract and conformance suite.
- **Pluggable domain runtimes**. Execute native Erlang aggregates
  or sandboxed QuickJS domains through WebAssembly.
- **Optional snapshots and notifications**. Reduce reconstruction
  costs and propagation latency without making correctness depend
  on either optimization.
- **Reproducible benchmarks**. Explore the performance characteristics
  of each storage backend under controlled workloads.

## Let's play

This project is a work in progress, and I welcome any feedback or contributions. If you're interested in [Event Sourcing](https://learn.microsoft.com/en-us/azure/architecture/patterns/event-sourcing), [Erlang/OTP](https://www.erlang.org/), or both, feel free to reach out!

### Live desktop

On the [live desktop](https://ccamel.github.io/erlang-event-sourcing-xp/), **Erlang Shell** starts `es_xp` on ETS, **Live Logs** follows the application's OTP log, and **Observer** inspects that same Erlang node. Try a deposit, let the aggregate idle for five seconds, then dispatch again to see rehydration. In Observer, use **Applications → es_kernel** for the supervision tree and **Table Viewer** for ETS.

The demo needs a browser with WebAssembly JSPI; use current Chrome or Edge on a desktop for the three-window layout. No guest network or persistent disk: reload for a clean session.

### Local Erlang shell

Start the Erlang [shell](https://www.erlang.org/docs/29/man/shell.html) and run the following commands to play with the `es_xp` example application. Start ETS before the host, then dispatch commands through `es_kernel:dispatch/1`.

<!-- DEMO-START -->

```erlang
%% Interactive demo showcasing the event sourcing engine.
%%
%% Usage:
%%     rebar3 shell < apps/es_xp/examples/demo_bank.script
%%
%% This script configures es_kernel to use the in-memory ETS backend for
%% both events and snapshots, then starts the store before the host.

%% Explicitly set the store backends (override defaults if needed)
application:load(es_kernel),
application:set_env(es_kernel, event_store, es_store_ets),
application:set_env(es_kernel, snapshot_store, es_store_ets),

io:format("~n[1] starting es_xp application (and dependencies)~n", []),
{ok, Started} = application:ensure_all_started([es_store_ets, es_xp]),
io:format(" -> ~p~n", [Started]),

AccountId = <<"123">>,

NewCommand = fun(Type, Amount) ->
    Command = es_contract_command:new(Type, 1, #{amount => Amount}),
    es_contract_command_envelope:new({bank_account, AccountId}, Command)
end,
Dispatch = fun(Envelope) ->
    Outcome = es_kernel:dispatch(Envelope),
    io:format(" -> ~p~n", [Outcome]),
    Outcome
end,

io:format("[2] deposit $100~n", []),
Deposit = NewCommand(deposit, 100),
{committed, 1} = Dispatch(Deposit),

io:format("[3] withdraw $10~n", []),
{committed, 2} = Dispatch(NewCommand(withdraw, 10)),

io:format("[4] retry the original deposit without crediting it again~n", []),
already_committed = Dispatch(Deposit),

io:format("[5] withdraw $1000 (business rejection)~n", []),
{rejected, insufficient_funds} = Dispatch(NewCommand(withdraw, 1000)),

%% An accepted_noop publishes no events. A failed attempt did not publish;
%% an unknown one might have. Reuse the same envelope for any retry.

ok.
```
<!-- DEMO-END -->

## Architecture

### Overview

This project is structured around the core principles of Event Sourcing:

- All changes are represented as immutable events.
- Aggregates handle commands and apply events to evolve their state.
- State is rehydrated from a compatible snapshot and the remaining events, or from the full stream.

### Kernel application & supervision

- `es_contract` is an OTP-only library. Native domains, store adapters and runtimes can use its types, constructors and behaviours without `es_kernel`. The runtime descriptor type is `es_contract_domain:descriptor()`. Projection behaviours stay in `es_projection`.
- Starting a store or runtime does not start `es_kernel`. Configure `event_store` (defaults to `es_store_ets`) and, optionally, `snapshot_store` (unset by default), then start the selected stores and kernel, e.g. `application:ensure_all_started([es_store_ets, es_kernel])`. The `es_xp` host ensures the configured stores are running before starting its projection and HTTP listener.
- The top-level supervisor (`es_kernel_sup`) starts:
  - `es_kernel_aggregate_sup`: the sole authority for starting workers, one temporary child per aggregate identity. Losing this supervisor ends the entire instance.
  - `es_kernel_snapshot_tasks` (only with a snapshot store): admits optional loads and saves without queuing them behind busy tasks.
  - `es_kernel_resolution_sup`: supervises the registered manager and temporary discovery tasks. A manager crash stops those tasks and rebuilds the index on demand, without restarting aggregate workers.
- `es_kernel:dispatch/1` validates the envelope and binds to one open instance. A delayed request cannot execute on a later application start.
- Independent readers acquire `{ok, Instance} = es_kernel_instance:current()` and use `es_kernel_instance:store(Instance)`. Application environment changes take effect only at the next start.

Kernel startup validates the selected store modules and the configuration,
but does not open connections or read a journal. Start dependencies before
admitting traffic and keep them available until kernel shutdown finishes.
Workers must remain linked to their supervisor and must not trap exits,
including inside callbacks.

Orderly shutdown closes the instance to new bindings and admissions, then asks
all workers to retire after their current work. `drain_timeout` (default
5,000 ms, range 1–4294967295) covers closure, inventory and retirement, not
the subsequent OTP tree shutdown. A drain warning distinguishes workers that
died without confirming retirement from those still pending at the deadline.
Neither count tells you whether a command committed. If a reply was lost,
retry the same envelope after restart.

When the original aggregate supervisor and every inventoried worker have
terminated, the next start can skip the VM scan. Without this proof, startup
waits for the old supervisor to terminate and checks native parentage across
the VM for surviving children, without killing or adopting them.
`recovery_timeout` (default 5,000 ms) bounds this proof, not replay. If startup
reports `execution_authority_unavailable`, wait for the old cohort to terminate
and retry. A failed attempt leaves the old instance closed. Even after a fully
confirmed drain, replay still obtains a safe journal head.

### Store abstraction

The store layer separates domain logic from persistence concerns through two behaviour contracts: `es_contract_event_store` for event persistence and `es_contract_snapshot_store` for optional snapshots. Backends implement these behaviours, and aggregates interact with stores through the unified `es_kernel_store` API.

#### Event Store

The event store is the heart of event sourcing persistence, designed as a `behaviour` (`es_contract_event_store`) that backends implement. It guarantees **ordering** (events replayed in sequence or global position order), **atomicity** (all-or-nothing persistence), and **immutability** (events never modified).

Events carry a stream-local `sequence`: `0` denotes an empty stream, the first
event has sequence `1`, and committed batches are contiguous. A snapshot
`revision` is the sequence of the last event applied to it.
Store backends also assign a monotonically increasing global `position`, separate
from the event map, for projections and global replay. Positions need not be
contiguous (for example after a PostgreSQL rollback).

Each journal record has exactly three parts:

- `headers`: a fresh 128-bit `id`, `stream_id` (`{AggregateType, Id}`), positive
  `sequence`, originating `command_id` and `recorded_at` in Unix milliseconds.
- `metadata`: the application map copied from the command, unchanged.
- `data`: a domain event created with `es_contract_event:new(Type, Version, Payload)`.
  The producer supplies the version, independently of the command version.

Use `es_contract_event_envelope:new(CommandEnvelope, Sequence, RecordedAt, Event)`
for direct writes. Raw reads keep the original event, including its version.
`{StreamId, Sequence}` uniquely identifies the stored event.

**Journal format break:** stop the host and back up its data before switching.
Use a fresh journal and separate snapshots and checkpoints, or convert offline
with an explicit mapping for all required fields. Old flat events and split
File logs are rejected, never migrated on startup. Do not reuse a PostgreSQL
volume containing the previous schema. Roll back code and matching data together.

**Required callbacks:** `append/3`, `command_committed/2`, `head/1`,
`global_head/0`, `read_stream/3` and `read_all/2`. Backends return pages of
data, not folds. Construct the kernel context with `es_kernel_store:new(EventStore)`
or `es_kernel_store:new(EventStore, SnapshotStore)` instead of a tuple.

```erlang
Store = es_kernel_store:new(es_store_ets),
{ok, Head} = es_kernel_store:head(Store, StreamId),
Collect = fun(#{data := Event}, Acc) -> {cont, [Event | Acc]} end,
{ok, NewestFirst} = es_kernel_store:fold(Store, StreamId, {1, Head + 1}, Collect, []).
```

A page read accepts `infinity` as its exclusive upper bound. A fold requires a
finite range within a published prefix. Capture the head once before scanning;
the fold never refreshes it. For `es_kernel_store:fold_all(Store, Range, Fun, Acc)`,
use `{0, Position + 1}` from `global_head(Store)` or `{0, 0}` for `empty`.
The reducer receives `{Position, Envelope}` instead of a stream envelope.
Positions can have gaps.

Reducers run in the caller. Return `{cont, Acc}` to continue, `{halt, Acc}`
to finish with `{ok, Acc}`, or `{error, Reason}` to stop with
`{error, {consumer_failed, Reason}}`. Page errors return
`{error, {read_failed, Reason}}`. Exceptions propagate without retry.

`es_kernel_store:append(Store, StreamId, ExpectedRevision, Events)` delegates
the atomic append. All backends validate the batch, reject a committed command
ID before comparing revisions, and return `{ok, ExpectedRevision + length(Events)}`
on success. An empty batch checks the revision but records no ID. A mismatch
returns `{error, {wrong_expected_revision, Expected, Actual}}`.

Aggregates append against their applied revision, independently of caller
preconditions. If the store contradicts that revision, the worker returns
`{failed, {wrong_expected_revision, Expected, Actual}}` and stops. A duplicate
detected at append after a negative lookup also stops the worker, but returns
`already_committed`. Neither case triggers catch-up or a second decision.

#### Command envelopes

`es_contract_command:new/3` describes the intent. Its arguments are the command
type, an explicit positive schema version and the payload. Address it to an
aggregate with `es_contract_command_envelope:new/2` or supply options with `new/3`:

```erlang
Command = es_contract_command:new(deposit, 1, #{amount => 100}),
Envelope = es_contract_command_envelope:new(
    {bank_account, <<"123">>}, Command,
    #{expected_revision => 0, metadata => #{tags => [<<"audit">>]}}
),
es_kernel:dispatch(Envelope).
```

- `headers` contains `aggregate`, a supplied or randomly generated 128-bit binary
  `id`, and an optional `expected_revision`. Omit the revision to impose no
  precondition. `0` requires an empty stream; a positive integer requires that
  exact revision. A mismatch returns `{failed, {precondition_failed, Expected, Actual}}`.
- `metadata` defaults to `#{}`. Keys must be atoms or binaries. Each event
  receives this map unchanged, including any tags. Command provenance and the
  kernel clock are separate: `headers.command_id` and `headers.recorded_at`.
- `data` is the only command argument seen by a native domain or guest:
  exactly `type`, `schema_version` and `payload`.

Direct maps have the same requirements. Unknown envelope, header or message
fields, including the old command `sequence`, and an explicit `undefined`
revision fail before routing with `{failed, {invalid_command_envelope, Reason}}`.

#### Command outcomes

`es_kernel:dispatch(Envelope)` and `es_kernel:dispatch(Envelope, Options)`
return an `es_contract_command_outcome:t()` directly. The only option is
`timeout`, in milliseconds:

```erlang
es_kernel:dispatch(Envelope, #{timeout => 1500}).
```

An empty options map uses the kernel's `dispatch_timeout` (default 5,000 ms,
configurable from 1 to 4,294,967,295). An explicit timeout can also be `0`
or `infinity`. Zero still checks the options, envelope and kernel availability
before returning `{failed, interaction_timeout}`. Infinity removes only the
caller's limit. Unknown keys and invalid values fail with `invalid_dispatch_options`.

One deadline covers validation, resolution, any renewal after passivation,
and waiting for the reply. Expiry before sending means `interaction_timeout`.
After sending, `{unknown, {transmission, timeout}}` means the caller stopped
waiting, **not** that the worker stopped executing.

| Outcome                                                              | Meaning                                                                             |
| -------------------------------------------------------------------- | ----------------------------------------------------------------------------------- |
| `{committed, Revision}`                                              | The batch is published. The worker applies it before handling the next command.     |
| `already_committed`                                                  | The stream already records this ID. Membership does not give the original revision. |
| `accepted_noop`                                                      | The domain accepted the command without events.                                     |
| `{rejected, Reason}`                                                 | The domain declined the command.                                                    |
| `{failed, Reason}`                                                   | This attempt did not publish. An earlier attempt may have committed.                |
| `{unknown, {append, Reason}}` or `{unknown, {transmission, Reason}}` | The store could not confirm publication or the caller lost the reply.               |

Retry by resubmitting the original envelope unchanged. Before checking the
precondition or deciding, the kernel checks `{StreamId, CommandId}` across
the entire stream, including any snapshot prefix. A failed lookup returns
`{failed, {command_lookup_failed, Reason}}`. A positive lookup returns
`already_committed` without comparing payloads. Rejections and no-ops leave
no record, so retrying can produce a different decision.

The HTTP example returns `200` with `outcome` and, for a new commit, `revision`.
Revision conflicts return `409` with `expected` and `actual`. An uncertain
outcome returns `503` with `error: "outcome_unknown"` rather than a definite
failure. Do not blindly repeat a POST: each request generates a new command ID.

#### Projections

`es_contract_projection` defines the read-side projection behaviour:

```erlang
-callback init() -> projection_state().
-callback name() -> atom().
-callback handle_event(Event, Position, State) -> {ok, NewState} | {error, Reason}.
-callback event_filter(Event) -> boolean().
```

`event_filter/1` is optional. It selects raw envelopes before normalization,
for example by `headers.stream_id` or `data.type`. Register every selected
aggregate type. Both modes deliver current `data` with the stored headers,
metadata and global position. A normalization error includes the stream,
sequence and position and never advances the checkpoint over that event.

Projection state is opaque to the runtime: it can be an in-memory view,
a repository or database session, a graph or column-store client, batching or
caching state, or any other context needed to maintain a derived, rebuildable,
query-oriented view. Projections are not intended for arbitrary reactions such
as emails, webhooks, or commands.

Each scan captures the last published global position once. Later publications
belong to the next scan. `es_projection` exposes two consumption modes:

- `run_once/3` initializes the projection, folds the global log from
  `start_position` (default `0`), calls `handle_event/3` for selected events,
  and returns `{ok, ProjectionState, LastPosition}`. Every invocation is an
  independent fold: it never loads or writes a checkpoint. An in-memory view is
  therefore supported here.
- `start/3` and `start_link/3` run fail-fast, continuous consumers. They load
  the last committed global position, resume at its successor (or
  `start_position` when absent), and commit each event position only after
  `handle_event/3` returns `{ok, NewState}`. Positions of filtered events are
  committed without invoking the callback. Event-store, normalization,
  checkpoint-store, and projection failures stop the runner.

Continuous runners poll independently (`poll_interval`, default 200 ms).
A confirmed nonempty `es_kernel_store:append/4` can also wake them early.
`es_kernel_notification` sends `events_available` hints by event store
module, regardless of snapshot configuration. The projection application
hosts this optional service. Neither writer nor reader waits for delivery.
A missed, duplicate or delayed hint never determines progress: the next
scan reads the journal, including direct writes and commits whose
acknowledgements were lost.

Continuous runners require a checkpoint store. Configure one per runner or for
the application:

```erlang
es_projection:start_link(StoreContext, Projection, #{
    checkpoint_store => es_projection_checkpoint_file
}).

application:set_env(es_projection, checkpoint_store, es_projection_checkpoint_file).
```

When neither source configures a store, startup returns
`{error, checkpoint_store_not_configured}`. The options value takes precedence
over the application value. `es_projection_checkpoint_ets` remains available
for tests and explicitly ephemeral deployments, but it does not survive a VM
restart. Its dedicated owner process prevents direct runner restarts from
discarding shared checkpoints. Use `es_projection_checkpoint_file` or another
durable backend when recovery across VM restarts is required.

Continuous delivery is at-least-once. Returning `{ok, NewState}` means the
projected-view mutation has reached that projection's required durability level.
If the runner crashes after the mutation but before its checkpoint commit, it
presents the event again. Projections must make targeted mutations idempotent
or deduplicate with `Position`; the runtime neither persists arbitrary callback
state nor provides exactly-once semantics across unrelated stores. A view that
exists only in `ProjectionState` is not a crash-safe continuous projection,
because the view disappears while a durable checkpoint remains.

The polling runner is fail-fast. `es_projection:start/3` starts runners under
the projection dynamic supervisor and tracks them by projection name through
the manager. `start_link/3` remains available for callers that want to own the
runner process directly.

#### Snapshot Store

A snapshot is a disposable copy of one stream's state. Events remain the source
of truth, and the kernel runs without any snapshot store.

```erlang
#{
    headers => #{stream_id => StreamId, revision => Revision,
                 snapshot_version => Version, recorded_at => RecordedAt},
    metadata => #{},
    data => State
}
```

`revision` is the sequence of the last event applied to `data`.
`snapshot_version` is a positive integer declared by the domain.

**Required Callbacks:**

```erlang
-callback store(es_contract_snapshot:t()) ->
    ok | {error, es_contract_snapshot_store:store_error()}.

-callback load_latest(es_contract_stream:id(), MaxRevision) ->
    {ok, es_contract_snapshot:t()}
    | not_found
    | {error, es_contract_snapshot_store:read_error()}.
```

`store/1` atomically publishes a first or higher revision, replaces an equal one
and ignores a lower one with `ok`. `load_latest/2` requires a finite bound and
never returns a newer revision. The bundled backends retain one snapshot per
stream, so a bound below it yields `not_found`.

#### Additional future features

- Add fault-tolerant projection state stores, snapshots, or changelogs.

#### Backend roadmap

| Backend                                                          | Status   | Icon                                                                                                                                                     | Capabilities       | Highlights                                                                                                            | Ideal use cases                                                                                   |
| ---------------------------------------------------------------- | -------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------ | --------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| [ETS](https://www.erlang.org/doc/apps/stdlib/ets.html)           | ✅ Ready | <img height="50" src="https://raw.githubusercontent.com/marwin1991/profile-technology-icons/refs/heads/main/icons/erlang.png" alt="ets-logo">            | Events + snapshots | In-memory storage with atomic batch publication and indexed command membership.                                       | Local development, benchmarks, ephemeral environments where latency matters more than durability. |
| File (pedagogical)                                               | ✅ Ready | 📁                                                                                                                                                       | Events + snapshots | Plain files (one Erlang term per line) under a configurable root dir, zero dependencies.                              | Learning/teaching runs where you want to peek at persisted state without external services.       |
| [Mnesia](https://www.erlang.org/docs/29/apps/mnesia/mnesia.html) | ✅ Ready | <img height="50" src="https://raw.githubusercontent.com/marwin1991/profile-technology-icons/refs/heads/main/icons/erlang.png" alt="mnesia-logo">         | Events + snapshots | Single-node, transactional RAM tables with coordinator recovery.                                                      | Volatile journals on one authoritative OTP node.                                                  |
| [PostgreSQL](https://www.postgresql.org/)                        | ✅ Ready | <img height="50" src="https://raw.githubusercontent.com/marwin1991/profile-technology-icons/refs/heads/main/icons/postgresql.png" alt="postgresql-logo"> | Events + snapshots | Transactional event batches, durable global positions, indexed event metadata, and snapshots encoded as Erlang terms. | Experiments requiring durable transactional storage and recovery across VM restarts.              |

PostgreSQL retains the complete event as an Erlang term in `BYTEA` for replay,
and exposes `aggregate_type`, `event_type`, and the recording time as indexed
columns for inspection. The unique `(stream_id, sequence)` constraint is also
the per-stream replay index.

Backends serialize append commits so a projection cannot checkpoint a later
position before an earlier concurrent batch becomes visible. ETS uses a local
append lock; Mnesia locks the journal position record in its transaction; PostgreSQL
uses a transaction-scoped advisory lock across connections and VMs. These locks
prioritize correctness over write throughput.

#### ETS journal lifetime and direct reads

Start `es_store_ets` as an OTP application or call `es_store_ets:start/0`.
The application owns the volatile tables, not the process that starts it.
Use a fresh journal: the old event table and separate counters are incompatible.
Native Erlang terms retain exact key identity, including `1` versus `1.0`.

`es_store_ets:append/3` requires a single command ID per nonempty batch.
It rejects malformed batches with `{error, {invalid_batch, Reason}}` before
checking `command_already_committed`, which takes precedence over a stale
revision. The writer publishes both ordered views and command membership
in one atomic ETS insert. No queued process can publish after writer death.
`head(Stream)` serializes with appends and returns `{ok, Revision}` from
published rows. `global_head()` returns `{ok, empty}` or `{ok, Position}`.
`command_committed(Stream, Id)` returns `{ok, Boolean}` without reserving an ID.
`read_stream(Stream, {From, To}, Limit)` returns `{ok, Events}` and
`read_all({From, To}, Limit)` returns `{ok, [{Position, Event}]}`. Use a positive
integer limit and an exclusive upper bound (`infinity` for an open-ended page).

Losing the owner ends the journal and retires its aggregate and projection
workers. A missing journal is a storage failure, not an empty history.
Before calling `es_store_ets:stop/0` to acknowledge the loss and starting a
fresh journal, stop the host and discard all external snapshots, read models
and projection checkpoints, including file-backed ones. Never reuse them
across journal lifetimes or VM restarts.

#### Mnesia transactions and recovery

`es_store_mnesia` supports the same direct reads, batch validation and command
deduplication as ETS. Use one authoritative node with local `ram_copies`.
The journal stores native Erlang terms with exact stream identity. Stop the
host and back up old tables before switching. The previous event and counter
layouts are rejected. Start with fresh tables, snapshots and checkpoints.
Reopening the adapter preserves the journal while Mnesia stays up. Losing
the RAM tables ends that journal; discard all derived state before starting
another one.

Call journal operations outside any enclosing Mnesia transaction. The caller
locks the journal position record before checking membership and revision.
A single transaction decides the events, global references and command key.
Death before the decision leaves nothing to publish. After the decision,
Mnesia can finish the transaction even after the caller dies. `head/1`
takes a conflicting read lock, so it cannot return an unresolved prefix.
A late replay after lock release rewrites only identical immutable rows:
the greatest published stream and global keys cannot move backwards.

#### PostgreSQL transactions and recovery

PostgreSQL supports the same direct reads, batch validation and command
deduplication as ETS. Each event stores its 128-bit `command_id`; the index
on `(stream_id, command_id)` is non-unique so a command can emit many events.
Stop the host and back up the database before switching. Use a fresh journal
with fresh snapshots and checkpoints. A journal without the command column
is rejected, not backfilled. PostgreSQL requires stable Erlang values: no
PIDs, ports, references or functions, including in nested payloads and keys.

The caller borrows an exclusive connection and is the only process that can
submit `COMMIT`. Publication occurs when PostgreSQL commits. If confirmation
is lost, `{error, {outcome_unknown, Reason}}` retires the worker; resubmit the
original command ID, not a new one. Losing the borrower or connection manager
discards the session but cannot undo a submitted commit. `head/1` acquires
the same transaction lock as append, then reads the revision in a fresh
`READ COMMITTED` statement. An abandoned append has therefore either committed
within that horizon or cannot publish later.

Snapshot queries use a separate pool and schema lock. Allow up to four
journal connections and 32 snapshot connections per VM, plus operational
headroom. The snapshot pool retains at most four idle sessions. A query
still running after its caller leaves occupies a slot until it finishes.
When all slots are busy the store reports `capacity_exceeded` instead of
queuing the query. Snapshot statements have a 30-second ceiling or the
server's shorter timeout.

#### File journal

Start `es_store_file` as an OTP application or call `es_store_file:start/0`.
Use one VM with exclusive access to the directory and a local filesystem
supporting atomic same-directory replacement. Do not share it between nodes.
The direct reads, revision checks and command deduplication work as for ETS.
Use values that round-trip exactly as UTF-8 Erlang terms. Back up the journal
before switching: a command ID cannot recur in separate batches of one stream.

The owner monitors the caller and grants one slot. Death before submission
releases it without writing. After submission, the owner finishes the complete
replacement even if the caller dies. It synchronizes, closes and verifies the
temporary log before renaming it over `event_log.dat`. That rename publishes
the batch. A lost reply can mean `outcome_unknown`; retry the same command ID.

Recovery rebuilds both views and command membership from the validated canonical
log only. If the owner died during rename, its successor first revokes the
unique temporary source through the same OTP file service. No read can pass
an unresolved rename. If that service was lost, stop the VM and establish
exclusive access again before reopening. Never promote a leftover temporary
file. Full-log replacement costs O(total log size). These guarantees cover
process failure, not power loss, directory durability or network filesystems.

### Aggregate

The _aggregate_ is implemented as a [gen_server](https://www.erlang.org/doc/apps/stdlib/gen_server.html) that owns event-sourcing infrastructure and delegates domain logic to a native Erlang module or an external domain runtime.

The core idea is to separate domain behavior from infrastructure:

- 🧩 **Domain implementation** — an Erlang module implementing `es_contract_aggregate`, or a domain executed by a module implementing `es_contract_domain`.
- ⚙️ **`es_kernel_domain`** — dispatches initialization, command decisions and event application to the selected runtime.
- 🚦 [`gen_server`](https://www.erlang.org/doc/apps/stdlib/gen_server.html) — the OTP mechanism that provides lifecycle management and message orchestration.

The `aggregate` provides:

- A [behaviour](https://www.erlang.org/doc/system/design_principles.html#behaviours) for domain-specific modules to implement.
- A generic [OTP](https://www.erlang.org/doc/system/design_principles.html) [gen_server](https://www.erlang.org/doc/apps/stdlib/gen_server.html) that:
  - Rehydrates state from events on startup.
  - Processes commands to produce events.
  - Applies events to evolve internal state.
  - Automatically passivates (shuts down) after inactivity.
  - Optionally saves snapshots of committed state at configurable intervals.

The following diagram shows how the system processes a command using the event-sourced aggregate infrastructure.

```mermaid
sequenceDiagram
    actor User
    participant Kernel as es_kernel (API)
    participant AggMgr as es_kernel_mgr_aggregate
    participant Task as es_kernel_resolution
    participant AggSup as es_kernel_aggregate_sup
    participant Agg as es_kernel_aggregate
    participant Store as Event Store
    participant DomainModule as Domain runtime

    User ->> Kernel: es_kernel:dispatch(Envelope)
    Kernel ->> AggMgr: resolve instance ID and aggregate identity

    opt first cache miss for this identity
        AggMgr ->> Task: start shared lookup
        Task ->> AggSup: locate or start by identity
        AggSup -->> Task: {ok, Pid}
        opt new worker
            Agg ->> Agg: check parent and admit
            Agg ->> Store: capture head and replay
        end
        Task ->> Agg: discover
        Agg -->> Task: incarnation
        Task -->> AggMgr: resolution result
    end

    AggMgr -->> Kernel: incarnation
    Kernel ->> Agg: execute with incarnation ID and envelope
    Agg ->> Store: command_committed(Stream, CommandId)
    Store -->> Agg: {ok, false}
    Agg ->> Agg: check expected revision
    Agg ->> DomainModule: handle_command(Data, State)
    Agg ->> Agg: validate current versions
    Agg ->> Store: append(Stream, Revision, Envelopes)
    Store -->> Agg: {ok, NewRevision}

    Agg -->> Kernel: {committed, NewRevision}
    par return to caller
        Kernel -->> User: {committed, NewRevision}
    and materialize before next command
        loop For each Event
            Agg ->> DomainModule: apply_event(Event, State)
        end
    end
```

#### Domain runtimes

Register a domain and its event catalogue together at startup:

```erlang
ok = es_kernel_registry:register(bank_account, #{
    domain => #{runtime => erlang, module => bank_account_aggregate}
}).
```

Omitting `event_schema` accepts only V1 for any valid event type. To evolve
payloads, add `event_schema => Provider` to the declaration. The provider
implements `es_contract_event_schema`: `versions/0` lists every readable type
and its current positive version, including retired types. `upcast/1` takes
one historical event and returns `{ok, NextPayload}` or `{error, Reason}`.
The kernel preserves the type and increments the version one step at a time.
Only replay and projection delivery upcast. An invalid, unknown or non-current
emission prevents the entire batch from being appended.

`es_kernel_registry:domain/1` and `event_schema/1` resolve independently.
A declaration without `domain` is read-only. Unknown types have no fallback.
Validation failures return `{error, Reason}`. Identical registrations are
idempotent; conflicting ones fail even under concurrent startup. Declarations
last for the VM lifetime. Keep provider, runtime and guest code immutable.

Native `es_contract_aggregate` callbacks return state from `init/0` and
`apply_event/2`, and `{accepted, Events}` or `{rejected, Reason}` from
`handle_command/2`. An empty accepted list is a successful no-op. Only the
versioned messages reach the domain. Native exceptions propagate through OTP.

External domains set `domain => #{runtime => RuntimeModule, ...}` and implement
`es_contract_domain`. Start their dependencies explicitly. Each callback takes
the descriptor first and distinguishes a result from an execution failure:

```erlang
init(Descriptor) -> {ok, State} | {error, Failure}.
handle_command(Descriptor, Command, State) -> {ok, Decision} | {error, Failure}.
apply_event(Descriptor, Event, State) -> {ok, NewState} | {error, Failure}.
```

A business rejection returns `{rejected, Reason}` to the caller. A failed decision
returns `{failed, {execution_failed, Failure}}` and stops the worker. Neither case
publishes events. Failure to initialize or replay prevents activation. Failure
to apply after append stops the worker without rolling back the committed batch.

#### WASM domains

The optional `es_runtime_wasm` library application depends on `es_contract` and
[erlang_wasm](https://github.com/benoitc/erlang_wasm). It owns the QuickJS adapter,
JSON/WASI protocol and sandbox; there is no dependency in the opposite direction.

A QuickJS domain receives its module path from deployment configuration:

```erlang
{ok, _} = application:ensure_all_started([es_store_ets, es_runtime_wasm, es_kernel]),
{ok, QjsModule} = application:get_env(es_xp, qjs_module),
es_kernel_registry:register(
    promotion_campaign,
    #{domain => #{
        runtime => es_runtime_wasm_qjs,
        module => QjsModule,
        source => filename:join(code:priv_dir(es_xp), "promotion_campaign.js"),
        timeout => 5000,
        limits => #{fuel => infinity, max_memory_pages => 4096}
    }}
).
```

`qjs_module` names a QuickJS guest supplied by the deployment. The included
example downloads its pinned guest into the user cache and sets this value
before starting `es_xp`, which starts `es_runtime_wasm` only when `qjs_module` is
configured. The experiment's release bundles the optional adapter without
starting it by default. Standalone consumers of `es_kernel` need neither the
adapter nor its WASM dependency. Configure `wasm_scratch_dir` under the
`es_runtime_wasm` application, not `es_kernel`.

The JavaScript program exposes `main(input)` and handles three operations:

`init` and `apply` return `{"state": ...}`. `decide` returns `{"accepted": [...]}`
or `{"rejected": ...}`. Both message kinds have exactly `type`, `schema_version`
and `payload`. Types travel as strings; emitted types remain binaries. Supply
JSON values with UTF-8 binary keys and strings, safe integers, nonintegral
floats, lists, maps, booleans or `null`. A lossy conversion is an execution
failure, not a rejection. Each call receives a
fresh WASM instance, a private read-only directory, deterministic random input,
no network, a memory limit, and a process-level deadline.

Kernel routing calls do not impose a second API deadline: the domain descriptor's
`timeout` controls each guest invocation, so a domain timeout returns an error
rather than making the caller exit after five seconds.

Run the included example:

```sh
rebar3 shell < apps/es_xp/examples/demo_wasm_promotion.script
```

#### Domain runtime roadmap

A runtime implements `es_contract_domain`; the Erlang kernel keeps event
persistence, replay, snapshots and supervision. The WASM guest operations are
`init`, `decide` and `apply`, with explicit versioned events. All WASM
rows use [erlang_wasm](https://github.com/benoitc/erlang_wasm): an AssemblyScript
guest would expose the domain ABI directly, while QuickJS, Lua and CPython host
a language runtime inside the guest.

| Domain runtime        | Status     | Icon                                                                                                                                             | Capabilities                   | Highlights                                                            | Ideal use cases                                                  |
| --------------------- | ---------- | ------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------ | --------------------------------------------------------------------- | ---------------------------------------------------------------- |
| Erlang/OTP            | ✅ Ready   | <img height="50" src="https://raw.githubusercontent.com/marwin1991/profile-technology-icons/refs/heads/main/icons/erlang.png" alt="erlang-logo"> | Native `es_contract_aggregate` | Direct BEAM execution; baseline contract.                             | Idiomatic Erlang domains and the lowest-overhead path.           |
| WASM / QuickJS        | ✅ Ready   | ⚡                                                                                                                                               | JSON + WASI                    | QuickJS interprets the supplied JavaScript guest.                     | Sandboxed dynamic rules and JavaScript experiments.              |
| WASM / AssemblyScript | 🛠️ Planned | 🔷                                                                                                                                               | Direct WASM domain ABI         | Compiled guest; no embedded language runtime.                         | Comparing direct compiled plugins with hosted guests.            |
| WASM / Lua            | 🛠️ Planned | 🌙                                                                                                                                               | JSON + WASI                    | Lua runtime hosted in the WASM guest.                                 | Compact scripting-language experiments.                          |
| WASM / CPython        | 🛠️ Planned | 🐍                                                                                                                                               | JSON + WASI                    | CPython runtime hosted in the WASM guest; native extensions excluded. | Testing heavyweight interpreted guests and their lifecycle cost. |

#### Passivation

Each aggregate instance (a `gen_server`) is automatically passivated — i.e., stopped — after a period of inactivity.

This helps:

- Free up memory in long-lived systems
- Keep the number of live processes bounded
- Rehydrate state on demand from the event store

Set `inactivity_timeout` in the `es_kernel` application environment before
startup (default 5,000 ms; `infinity` disables passivation):

```erlang
application:set_env(es_kernel, inactivity_timeout, 10000).
```

An idle worker publishes retirement only after replying to every started
command and finishing materialization. It then stops without taking another
command. Callers can still observe that retirement after the worker has gone.

If retirement wins before execution, the caller resolves the same identity
again within the original instance and deadline. It sends the unchanged
envelope only when non-execution is proven. A reply sent before retirement
wins over a later exit. A crash or lost reply alone never authorizes a retry.

#### Snapshots

Recovery first captures the committed stream head `H`. It asks the snapshot
store for the latest revision `K` at or below `H`. If the stream and current
domain version match, the worker uses the saved state without calling `init`
and replays only `[K + 1, H + 1)`. At `K = H` it reads no event page.
A missing, unreadable or incompatible snapshot means replay from the initial
state. A failed head read, a gap or an incomplete replay prevents activation.

Change `snapshot_version` whenever the stored state would no longer equal
replay of the same prefix under the current domain rules.

A snapshot is saved when all of these hold:

- `snapshot_interval` is positive and the committed revision is a multiple of it
  (with `10`: revisions 10, 20, 30...);
- a `snapshot_store` is configured;
- the domain declares a version: `snapshot_version/0` for a native domain,
  `snapshot_version/1` for a runtime module. The QuickJS runtime reads the
  `snapshot_version` key of its descriptor.

Without a snapshot store or version callback, the kernel skips both reads
and writes. Otherwise each load or save runs outside the aggregate, with a
single `snapshot_timeout` budget (default 1,000 ms, range 1–4294967295) for
admission, version lookup, storage and reply. A load checks the version only
if it finds a candidate. A save checks it before constructing the snapshot.

`max_snapshot_tasks` limits concurrent attempts per kernel (default 16,
positive integer). When all slots are busy, replay starts from the initial
state and saves are skipped. A timeout abandons the reply, not necessarily
the storage operation. A late write cannot replace a newer revision. Errors
are logged and never change a confirmed command outcome.

Custom adapters must keep mandatory journal and runtime resources available
even if snapshot work stalls. Leave `snapshot_store` unset if they cannot.

**Configuration:**

```erlang
% sys.config
{es_kernel, [
    {snapshot_store, es_store_ets},
    {snapshot_interval, 10},
    {snapshot_timeout, 1000},
    {max_snapshot_tasks, 16}
]}
```

`snapshot_interval` of `0` (the default) disables writes, not recovery from an existing snapshot.

### Aggregate Manager

The _aggregate manager_ is a [gen_server](https://www.erlang.org/doc/apps/stdlib/gen_server.html) started by `es_kernel_resolution_sup` and registered as `es_kernel_mgr_aggregate`. Its cache is not an ownership registry. After a restart it rediscovers existing workers through the same aggregate supervisor.

It receives only the bound kernel instance ID, aggregate identity and
interaction deadline. On a cache miss, callers for the same identity share
one temporary task. The task locates or starts a worker through
`es_kernel_aggregate_sup`, then obtains the worker's own incarnation. This
opaque reference identifies one activation, not just a PID. The manager
monitors it and evicts retired or terminated activations.

The caller addresses the worker directly. A manager restart cannot interrupt
an established transmission. Each aggregate processes commands serially;
concurrent callers have no submission-order guarantee. A blocked replay
does not prevent resolution of another identity.

Configure these positive integer limits in `es_kernel` before startup:

| Setting                      |  Default | Meaning                                                                                                           |
| ---------------------------- | -------: | ----------------------------------------------------------------------------------------------------------------- |
| `resolution_timeout`         | 5,000 ms | One budget for lookup, activation, replay and discovery, independent of caller deadlines.                         |
| `max_pending_resolutions`    |    1,024 | Concurrent identities awaiting discovery. A new miss beyond this limit fails with `resolution_capacity_exceeded`. |
| `max_waiters_per_resolution` |    1,024 | Interested callers per identity, including the first. Further callers fail with `waiter_capacity_exceeded`.       |

Cache hits consume neither slot. Callers can join an existing task even
when all identity slots are taken. These limits bound admitted work, not
incoming messages. Caller expiry does not cancel shared work or extend its
budget. Even with no waiters, a successful lookup warms the cache. A
`resolution_timeout` stops the task, not the worker; a later submission
can discover that worker without starting a second replay.

Failure to resolve returns `{failed, {resolution_failed, Reason}}` unless the
caller's own deadline expired. Unexpected worker death after sending without
a reply returns `{unknown, {transmission, {worker_down, Reason}}}`.

```mermaid
flowchart LR
    %% Supervision tree
    Kernel((es_kernel<br>application)):::app
    KernelSup([es_kernel_sup]):::supervisor
    AggSup([es_kernel_aggregate_sup]):::supervisor
    ResolutionSup([es_kernel_resolution_sup]):::supervisor
    Snapshots([es_kernel_snapshot_tasks<br>optional]):::manager
    AggMgr([es_kernel_mgr_aggregate<br>singleton]):::manager

    %% Aggregate Instances
    AggOrder((order<br>order-123)):::aggregate
    AggUser((user<br>user-456)):::aggregate

    Kernel --> KernelSup
    KernelSup -.->|supervises| AggSup
    KernelSup -.->|supervises| Snapshots
    KernelSup -.->|supervises| ResolutionSup
    ResolutionSup -.->|supervises| AggMgr
    ResolutionSup -.->|supervises| Task[es_kernel_resolution]
    Task -->|locate or start| AggSup
    Task -->|result| AggMgr
    AggSup -.->|starts| AggOrder
    AggSup -.->|starts| AggUser
    Caller[es_kernel:dispatch] -->|resolve| AggMgr
    Caller -->|execute| AggOrder
    Caller -->|execute| AggUser
    AggMgr -.->|monitor| AggOrder
    AggMgr -.->|monitor| AggUser

    AggOrder -->|apply<br>events| AggOrder
    AggUser -->|apply<br>events| AggUser

    classDef supervisor stroke-dasharray: 5 5,stroke-width:2;
    classDef manager stroke:#5b4ae0,stroke-width:2;
    classDef aggregate stroke:#222,stroke-width:1.5;
    classDef app stroke:#0b67a3,stroke-width:2;
```

## Performance

How much does a globally ordered event journal cost? How does command
deduplication behave as history grows? What happens when independent
aggregates publish concurrently?

The project includes a reproducible benchmark suite to explore these
questions across all four storage backends.

```sh
just bench-list
just bench-store ets
just bench-store-all smoke
```

- [Benchmark methodology and reproduction](bench/README.md)
- [Recorded performance baseline](bench/BASELINE.md)
- [Raw measurements](bench/baseline/)

The backends have different durability guarantees and failure models.
Interpret their performance in that context.

## Development

`just` lists the available development recipes:

```sh
just
```

## Build

```sh
just build-erlang
```

## Docker

The Docker image builds the OTP 29 production release and runs it as an
unprivileged user.

```sh
just build-docker
just docker-up
```

Published images are available from GitHub Container Registry:

```sh
docker pull ghcr.io/ccamel/erlang-event-sourcing-xp:<tag>
```

The HTTP API listens on port `8080`:

```sh
curl http://localhost:8080/healthz
curl -X POST http://localhost:8080/api/accounts/123/deposit \
  -H 'content-type: application/json' \
  -d '{"amount":100}'
curl http://localhost:8080/api/accounts/123
```

Commands append events; queries never read the event store.
`GET /api/accounts/:id` reads `es_xp_balance_view`, the in-memory read model
maintained by the bank-account projection, so it is eventually consistent: a
read right after a command may not reflect it yet. Its `position` is the last
global-log position applied to the view (`null` before the first one), so
clients can observe projection lag. The view also stores the projection
checkpoint, so a restarted view replays the log instead of resuming with lost
balances.

`compose.yaml` starts PostgreSQL and configures the release to use
`es_store_postgres` for events and snapshots. Its named `postgres_data` volume
survives container recreation and `docker compose down`. Use a new Compose
project name for a clean journal rather than deleting existing data.

Connection settings are supplied through `POSTGRES_DB`, `POSTGRES_USER`, and
`POSTGRES_PASSWORD`, each defaulting to `es_xp`.

## Test

```sh
just test-erlang
```

For the PostgreSQL tests set `ES_POSTGRES_TEST=true` and point
`ES_POSTGRES_TEST_HOST` and `ES_POSTGRES_TEST_PORT` at a disposable PostgreSQL
service. Its test role must be able to create isolated test databases and
terminate its own sessions. Do not run fault injection on a live journal.

The release acceptance run uses OTP 29 and a pinned QuickJS guest:

```sh
export ERL_FLAGS='-enable-feature all'
ES_POSTGRES_TEST=true just test-erlang-cover
rebar3 as prod release
just smoke-packaged
```

The PostgreSQL flag is required: otherwise its test generators are omitted.
The WASM tests require the QuickJS guest pinned in
`es_runtime_wasm_qjs_tests`; they download and verify it if absent. The
packaged smoke starts a separate ETS journal and checks HTTP dispatch and the
projected balance. To also check the guest's command, duplicate and projection
path, pass a guest-stage image after the release path:

```sh
just smoke-packaged _build/prod/rel/es_xp <guest-image>
```

The browser guest is built separately with `just build-demo`.

The acceptance suites exercise these physical failure boundaries:

| Backend    | Failure schedules                                                                                                       |
| ---------- | ----------------------------------------------------------------------------------------------------------------------- |
| ETS        | Writer death before and during insertion and before reply; table and owner loss.                                        |
| File       | Writer and owner death before sync, after sync, around rename and before reply; pending and unresolved rename recovery. |
| Mnesia     | Death before locking, on transaction retry, after the decision and during coordinator recovery; late redo.              |
| PostgreSQL | Borrower and manager death, disconnect before and during commit, lost acknowledgement and blocked snapshot sessions.    |

The same event and snapshot contract cases run on all four adapters. The
assembly matrix also checks replay, duplicate commands and same-VM restart
with native and QuickJS domains, mixed stores and optional services disabled.

## Lint

```sh
just fmt                  # format Erlang, Markdown, and Nix
just sync-readme          # update the generated README demo
just lint                 # static checks, without changing files
just lint-readme          # check the generated README demo
just lint-commits         # check the latest commit message
just check                # full local quality gates
```

`just --list` groups all available recipes by purpose. Formatting recipes modify
files; lint recipes only check them. Commit linting requires Node.js and npm;
`npx` downloads commitlint on first use. The full check requires the development
tools, Nix, and Docker; it starts a disposable PostgreSQL container for tests.
