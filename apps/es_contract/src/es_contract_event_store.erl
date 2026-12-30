-module(es_contract_event_store).

-moduledoc """
An immutable journal with stream and global views of the same publications.
Reads return raw historical envelopes, never invoke consumers and never omit
unreadable records. A published prefix remains visible across page reads.
""".

-export([validate_batch/3]).
-export_type([position/0, positioned_event/0, append_error/0, read_error/0]).

-type position() :: non_neg_integer().
-type positioned_event() :: {position(), es_contract_event_envelope:t()}.

-type append_error() ::
    command_already_committed
    | {wrong_expected_revision, es_contract_aggregate:revision(), es_contract_aggregate:revision()}
    | {invalid_batch, term()}
    | {storage_failure, term()}
    | {outcome_unknown, term()}.

-type read_error() ::
    {invalid_range, term()}
    | {invalid_limit, term()}
    | {storage_failure, term()}
    | {corrupted_event, term()}.

-doc """
Validate the batch, then atomically check membership before comparing the
revision and publishing both views. Empty batches check only the revision
and record no command. Only `outcome_unknown` leaves publication uncertain.
""".
-callback append(
    es_contract_stream:id(), es_contract_aggregate:revision(), [es_contract_event_envelope:t()]
) -> {ok, es_contract_aggregate:revision()} | {error, append_error()}.

-doc "Whether a published batch in this stream records the command ID. Reserves nothing.".
-callback command_committed(es_contract_stream:id(), es_contract_command_envelope:id()) ->
    {ok, boolean()} | {error, read_error()}.

-doc """
Return the committed revision (zero for an empty stream). A successful read
after a writer dies must include its outstanding appends or preclude their
later publication.
""".
-callback head(es_contract_stream:id()) ->
    {ok, es_contract_aggregate:revision()} | {error, read_error()}.

-doc "Last published position. Position zero is distinct from an empty journal.".
-callback global_head() -> {ok, position() | empty} | {error, read_error()}.

-doc "First Limit envelopes in the half-open range, in stream sequence order.".
-callback read_stream(es_contract_stream:id(), es_contract_range:range(), pos_integer()) ->
    {ok, [es_contract_event_envelope:t()]} | {error, read_error()}.

-doc "First Limit entries in the half-open range, in increasing, possibly sparse position order.".
-callback read_all(es_contract_range:range(), pos_integer()) ->
    {ok, [positioned_event()]} | {error, read_error()}.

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
