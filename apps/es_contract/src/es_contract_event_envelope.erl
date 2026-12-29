-module(es_contract_event_envelope).
-moduledoc "A stored event with immutable identity, stream coordinates and command provenance.".

-export([new/4, validate/1, key/1]).

-export_type([id/0, headers/0, t/0, t/1, t/2, key/0]).

-type id() :: <<_:128>>.

-type headers() :: #{
    id := id(),
    stream_id := es_contract_stream:id(),
    sequence := es_contract_stream:sequence(),
    command_id := es_contract_command_envelope:id(),
    recorded_at := es_contract_envelope:timestamp()
}.

-type t(Metadata, Event) ::
    es_contract_envelope:t(headers(), Metadata, Event).
-type t(Event) :: es_contract_envelope:t(headers(), Event).
-type t() :: t(es_contract_event:t()).

-type key() :: {es_contract_stream:id(), es_contract_stream:sequence()}.

-spec new(
    es_contract_command_envelope:t(),
    es_contract_stream:sequence(),
    es_contract_envelope:timestamp(),
    es_contract_event:t()
) -> t().
new(
    #{headers := #{aggregate := StreamId, id := CommandId}, metadata := Metadata},
    Sequence,
    RecordedAt,
    Event
) ->
    Headers = #{
        id => crypto:strong_rand_bytes(16),
        stream_id => StreamId,
        command_id => CommandId,
        sequence => Sequence,
        recorded_at => RecordedAt
    },
    Envelope = #{headers => Headers, metadata => Metadata, data => Event},
    case validate(Envelope) of
        ok -> Envelope;
        {error, Reason} -> error({invalid_event_envelope, Reason})
    end.

-spec key(t()) -> key().
key(#{headers := #{stream_id := StreamId, sequence := Sequence}}) ->
    {StreamId, Sequence}.

-doc "Structural validation only. A store need not know the schema catalogue.".
-spec validate(term()) ->
    ok
    | {error,
        invalid_event_envelope
        | invalid_metadata
        | invalid_metadata_key
        | es_contract_message:validation_error()}.
validate(
    #{
        headers := #{
            id := <<_:128>>,
            stream_id := {Type, _},
            sequence := Seq,
            command_id := <<_:128>>,
            recorded_at := At
        } = Headers,
        metadata := Metadata,
        data := Data
    } = Envelope
) when
    map_size(Envelope) =:= 3,
    map_size(Headers) =:= 5,
    is_atom(Type),
    is_integer(Seq),
    Seq > 0,
    is_integer(At),
    At >= 0
->
    maybe
        ok ?= es_contract_envelope:validate_metadata(Metadata),
        es_contract_message:validate(Data)
    end;
validate(_) ->
    {error, invalid_event_envelope}.
