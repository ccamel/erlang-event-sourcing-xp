-module(es_contract_event).

-export([
    new/6,
    from_storage/1,
    from_command/5,
    command_id/1,
    key/1,
    with_metadata/2,
    put_metadata/3,
    map_payload/2
]).

-export_type([
    id/0,
    aggregate_type/0,
    stream_id/0,
    sequence/0,
    type/0,
    metadata_key/0,
    metadata_value/0,
    metadata/0,
    payload/0,
    t/0,
    key/0
]).

%%--------------------------------------------------------------------
%% Types
%%--------------------------------------------------------------------

-doc "Aggregate type identifier, specifying which kind of aggregate this event belongs to.".
-type aggregate_type() :: atom().

-doc """
Aggregate identifier, uniquely identifying an aggregate instance.

Can be any term (UUID, binary, integer, etc.).
""".
-type aggregate_id() :: term().

-doc """
Stream identifier, uniquely identifying an event stream.

A stream is identified by a tuple of {AggregateType, AggregateId}, ensuring no collisions
across different aggregate types and instances.
""".
-type stream_id() :: {aggregate_type(), aggregate_id()}.

-doc """
Last committed stream sequence: `0` means empty, events start at `1`.
Committed events are contiguous and strictly increasing within a stream.
""".
-type sequence() :: non_neg_integer().

-doc "Type identifier for the event, describing what happened.".
-type type() :: atom() | binary().

-doc "Metadata map containing contextual information about the event.".
-type metadata_key() :: atom() | binary().
-type metadata_value() :: term().
-type metadata() :: #{metadata_key() => metadata_value()}.

-doc """
Event payload containing the event-specific data.

The payload is the actual domain data that describes what changed in the system.
""".
-type payload() :: term().

-doc """
Event data structure.

An event represents a fact that something has happened in the system. It consists of:
- `id`: Random 128-bit binary identity, generated once before persistence
- `aggregate_type`: The aggregate type this event belongs to
- `type`: The type of event that occurred
- `stream_id`: Identifier of the stream this event belongs to
- `sequence`: One-based position of this event in its stream
- `headers`: Originating command ID and recording time for command-produced events
- `metadata`: Application metadata, including any tags
- `payload`: The actual event data describing what changed
""".
-type t() :: #{
    id := id(),
    aggregate_type := aggregate_type(),
    type := type(),
    stream_id := stream_id(),
    sequence := sequence(),
    metadata := metadata(),
    headers => #{
        command_id := es_contract_command_envelope:id(),
        recorded_at := es_contract_envelope:timestamp()
    },
    payload := payload()
}.

-doc """
Composite key uniquely identifying an event.

The key is a tuple of the StreamId and the Sequence that uniquely identifies
an event within the entire event store.
""".
-type key() :: {stream_id(), sequence()}.

-doc "Opaque 128-bit event identity, preserved unchanged by storage and replay.".
-type id() :: <<_:128>>.

%%--------------------------------------------------------------------
%% Functions
%%--------------------------------------------------------------------

-spec new(aggregate_type(), type(), stream_id(), sequence(), metadata(), payload()) -> t().
new(AggregateType, Type, StreamId, Sequence, Metadata, Payload) ->
    #{
        id => crypto:strong_rand_bytes(16),
        aggregate_type => AggregateType,
        type => Type,
        stream_id => StreamId,
        sequence => Sequence,
        metadata => Metadata,
        payload => Payload
    }.

-doc "Read a historical `event_id` as `id` without rewriting the stored event.".
-spec from_storage(map()) -> map().
from_storage(#{event_id := Id} = Event) ->
    maps:remove(event_id, Event#{id => Id});
from_storage(Event) when is_map(Event) ->
    Event.

-doc "Keep provenance separate from the caller's metadata, even for identically named keys.".
-spec from_command(
    es_contract_command_envelope:t(),
    type(),
    sequence(),
    es_contract_envelope:timestamp(),
    payload()
) -> t().
from_command(
    #{headers := #{aggregate := {AggregateType, _} = Stream, id := Id}, metadata := Metadata},
    Type,
    Sequence,
    RecordedAt,
    Payload
) ->
    Event = new(AggregateType, Type, Stream, Sequence, Metadata, Payload),
    Event#{headers => #{command_id => Id, recorded_at => RecordedAt}}.

-doc "Before command envelopes, the kernel recorded provenance in event metadata.".
-spec command_id(t()) -> es_contract_command_envelope:id() | undefined.
command_id(#{headers := #{command_id := Id}}) ->
    Id;
command_id(#{metadata := #{command_id := <<_:128>> = Id}}) ->
    Id;
command_id(_) ->
    undefined.

-spec key(t()) -> key().
key(#{stream_id := S, sequence := Seq}) ->
    {S, Seq}.

-spec with_metadata(metadata(), t()) -> t().
with_metadata(Meta, Event) when is_map(Event) ->
    Event#{metadata := Meta}.

-spec put_metadata(metadata_key(), metadata_value(), t()) -> t().
put_metadata(Key, Value, #{metadata := Meta} = Event) ->
    Event#{metadata := Meta#{Key => Value}}.

-spec map_payload(fun((payload()) -> payload()), t()) -> t().
map_payload(Fun, #{payload := Payload} = Event) ->
    Event#{payload := Fun(Payload)}.
