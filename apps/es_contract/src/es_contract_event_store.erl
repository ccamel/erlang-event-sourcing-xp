-module(es_contract_event_store).

-export([validate_append/3, validate_batch/3]).
-export_type([position/0]).

-doc """
Global position of an event in the event store log.

Positions are assigned by storage backends and are not part of the domain event
payload. They are monotonically increasing within a backend instance.
""".
-type position() :: non_neg_integer().

-moduledoc """
Behaviour for event store backends.

An event store backend is responsible for durable persistence and ordered retrieval
of domain events. It defines the functional capabilities required to persist and
retrieve events, independent of lifecycle management concerns.

Callbacks:
- `append/3` - atomically append events at an expected stream sequence
- `fold/4` - replay events of a single stream in order and fold them with a user function
- `fold_all/3` - replay events from the global event log in position order and fold them

Implementations must guarantee:

- ordering: events for a given stream are stored and replayed in strictly increasing
  sequence order
- atomicity: either all or none of the events in a batch are persisted
- immutability: persisted events must never be modified

Typical implementations include in-memory stores (ETS) and relational databases.

Note: backend implementations may provide `start/0` and `stop/0` functions for
lifecycle management, but these are not part of this behaviour contract.
""".

-doc """
Append events to an event stream.

The expected sequence is the last committed sequence: `0` means an empty
stream, and the first event has sequence `1`. Each batch must be contiguous,
starting at `ExpectedSequence + 1`. An empty append still checks the version.

Backends must atomically compare the stream's actual sequence with the expected
sequence and persist the entire batch. A mismatch returns
`{error, {wrong_expected_sequence, ExpectedSequence, ActualSequence}}`
without changing either the stream or the global log.

On success, return `{ok, NewSequence}`. On any failure, return `{error, Reason}`
and expose no partial batch. `validate_append/3` checks the batch shape, not the
stored version; the version comparison belongs inside the backend transaction.
""".
-callback append(StreamId, ExpectedSequence, Events) ->
    {ok, NewSequence} | {error, Reason}
when
    StreamId :: es_contract_stream:id(),
    ExpectedSequence :: es_contract_aggregate:revision(),
    Events :: [es_contract_event_envelope:t()],
    NewSequence :: es_contract_aggregate:revision(),
    Reason :: term().
-doc """
Retrieves events from a single stream and folds them into an accumulator.

This callback fetches events for the given `StreamId` within the specified sequence
`Range`, applies `FoldFun` to each event in sequence order, and returns the final
accumulator. It is typically used to rebuild aggregate state by replaying events.

- StreamId identifies the event stream.
 - FoldFun is a function `fun((Event, Sequence, AccIn) -> AccOut)` to process each event
   together with its sequence number in the stream.
- InitialAcc is the initial accumulator value (for example an empty state).
- Range is a sequence range defining which events to retrieve:
  - `es_contract_range:new(0, infinity)` to replay all events
  - `es_contract_range:new(N, infinity)` to replay from sequence N
  - `es_contract_range:new(M, N)` to replay a bounded sequence range

If the range is empty, implementations MUST return `{ok, InitialAcc}`.

On success, returns `{ok, Acc1}` where `Acc1` is the final accumulator.
On failure, implementations MUST return `{error, Reason}`.
Exceptions SHOULD be reserved for programmer errors or unrecoverable failures.
""".
-callback fold(StreamId, FoldFun, Acc0, Range) ->
    {ok, Acc1} | {error, Reason}
when
    StreamId :: es_contract_stream:id(),
    FoldFun :: fun(
        (
            Event :: es_contract_event_envelope:t(),
            Sequence :: es_contract_stream:sequence(),
            AccIn
        ) -> AccOut
    ),
    Acc0 :: term(),
    Range :: es_contract_range:range(),
    Acc1 :: term(),
    AccIn :: term(),
    AccOut :: term(),
    Reason :: term().

-doc """
Retrieves events from the global event log and folds them into an accumulator.

This callback is intended for projections and subscriptions on the read side
of a CQRS architecture. Unlike `fold/4`, which operates on a single stream
and uses sequence ranges, this function operates on the global event log and
uses position ranges.

Each persisted event is assigned a monotonically increasing global position
(offset) when written. This position enables:

- catch-up subscriptions (replay from position N)
- projection checkpointing (resume processing from last position)
- global event ordering for read models
- cross-aggregate queries

- FoldFun is a function `fun((Event, Position, AccIn) -> AccOut)` to process
  each event with its global position.
- InitialAcc is the initial accumulator value.
- Range is a position range (not a sequence range) defining which events to retrieve.
  Implementations MUST interpret this range in terms of global positions.


On success, returns `{ok, Acc1}` where `Acc1` is the final accumulator.
On failure, implementations MUST return `{error, Reason}`.
Exceptions SHOULD be reserved for programmer errors or unrecoverable failures.
""".
-callback fold_all(FoldFun, Acc0, Range) ->
    {ok, Acc1} | {error, Reason}
when
    FoldFun :: fun(
        (
            Event :: es_contract_event_envelope:t(),
            Position :: position(),
            AccIn
        ) -> AccOut
    ),
    Acc0 :: term(),
    %% position-based range
    Range :: es_contract_range:range(),
    Acc1 :: term(),
    AccIn :: term(),
    AccOut :: term(),
    Reason :: term().

-doc """
Validate stream coordinates and command provenance before consulting the journal.
An empty append has no command key. No schema catalogue is needed.
""".
-spec validate_batch(term(), term(), term()) ->
    {ok, es_contract_command_envelope:id() | undefined} | {error, {invalid_batch, term()}}.
validate_batch({Type, _} = Stream, Revision, Events) when
    is_atom(Type), is_integer(Revision), Revision >= 0
->
    validate_batch(Events, Stream, Revision + 1, undefined);
validate_batch(_, _, _) ->
    {error, {invalid_batch, invalid_stream_or_revision}}.

validate_batch([], _, _, Id) ->
    {ok, Id};
validate_batch([Event | Rest], Stream, Next, Id) ->
    case es_contract_event_envelope:validate(Event) of
        ok ->
            #{headers := #{stream_id := S, sequence := Seq, command_id := C}} = Event,
            case {S, Seq, C} of
                {Stream, Next, _} when Id =:= undefined; Id =:= C ->
                    validate_batch(Rest, Stream, Next + 1, C);
                {Stream, Next, _} ->
                    {error, {invalid_batch, mixed_command_ids}};
                {Stream, _, _} ->
                    {error, {invalid_batch, invalid_sequence}};
                _ ->
                    {error, {invalid_batch, wrong_stream}}
            end;
        {error, Reason} ->
            {error, {invalid_batch, Reason}}
    end;
validate_batch(_, _, _, _) ->
    {error, {invalid_batch, invalid_events}}.

-doc "Validate a batch before the backend's atomic expected-sequence check.".
-spec validate_append(
    es_contract_stream:id(),
    es_contract_aggregate:revision(),
    [es_contract_event_envelope:t()]
) ->
    ok
    | {error,
        invalid_expected_sequence | invalid_sequence | duplicate_event | invalid_event_envelope}.
validate_append(StreamId, Expected, Events) when
    is_integer(Expected), Expected >= 0, is_list(Events)
->
    validate_events(Events, StreamId, Expected + 1, Expected);
validate_append(_, _, _) ->
    {error, invalid_expected_sequence}.

validate_events([], _, _, _) ->
    ok;
validate_events([Event | Rest], StreamId, Next, Expected) ->
    case es_contract_event_envelope:validate(Event) of
        ok ->
            case es_contract_event_envelope:key(Event) of
                {StreamId, Next} -> validate_events(Rest, StreamId, Next + 1, Expected);
                {StreamId, Seq} when Seq > Expected, Seq < Next -> {error, duplicate_event};
                {StreamId, _} -> {error, invalid_sequence};
                {Other, _} -> error({badarg, Other})
            end;
        {error, _} ->
            {error, invalid_event_envelope}
    end.
