-module(es_contract_snapshot).

-export([
    new/5,
    key/1,
    with_metadata/2,
    put_metadata/3,
    map_state/2
]).

-export_type([
    version/0,
    aggregate_type/0,
    stream_id/0,
    sequence/0,
    metadata_key/0,
    metadata_value/0,
    metadata/0,
    state/0,
    t/0,
    key/0
]).

%%--------------------------------------------------------------------
%% Types
%%--------------------------------------------------------------------

-doc "Aggregate type identifier, specifying which kind of aggregate this snapshot belongs to.".
-type aggregate_type() :: atom().
-type version() :: pos_integer().

-doc """
Aggregate identifier, uniquely identifying an aggregate instance (can be UUID, binary, etc.).
""".
-type aggregate_id() :: term().

-doc """
Stream identifier, uniquely identifying an event stream.

A stream is identified by a tuple of {AggregateType, AggregateId}, ensuring no collisions
across different aggregate types and instances.
""".
-type stream_id() :: {aggregate_type(), aggregate_id()}.

-doc "Last applied event sequence; 0 denotes the initial state, events start at 1.".
-type sequence() :: non_neg_integer().

-doc "Metadata map containing contextual information about the event.".
-type metadata_key() :: atom() | binary().
-type metadata_value() :: term().
-type metadata() :: #{metadata_key() => metadata_value()}.

-doc "Aggregate state captured by the snapshot. Opaque to the kernel.".
-type state() :: term().

-doc """
Snapshot data structure.
A snapshot represents a point-in-time capture of an aggregate's state. It consists of:
- `aggregate_type`: The aggregate type this snapshot belongs to
- `stream_id`: Identifier of the stream this snapshot is for
- `sequence`: Position in the event stream up to which the snapshot reflects
- `metadata`: Additional contextual information (timestamp, etc.)
- `state`: The actual aggregate state at that point in time
""".
-type t() :: #{
    aggregate_type := aggregate_type(),
    stream_id := stream_id(),
    sequence := sequence(),
    metadata := metadata(),
    state := state()
}.

-doc """
Composite key uniquely identifying a snapshot.

The key is a tuple of the StreamId and the Sequence that uniquely identifies
a snapshot within the entire snapshot store.
""".
-type key() :: {stream_id(), sequence()}.

%%--------------------------------------------------------------------
%% Functions
%%--------------------------------------------------------------------

-spec new(aggregate_type(), stream_id(), sequence(), metadata(), state()) -> t().
new(AggregateType, StreamId, Sequence, Metadata, State) ->
    #{
        aggregate_type => AggregateType,
        stream_id => StreamId,
        sequence => Sequence,
        metadata => Metadata,
        state => State
    }.

-spec key(t()) -> key().
key(#{stream_id := S, sequence := Seq}) ->
    {S, Seq}.

-spec with_metadata(metadata(), t()) -> t().
with_metadata(Meta, Snap) when is_map(Snap) ->
    Snap#{metadata := Meta}.

-spec put_metadata(metadata_key(), metadata_value(), t()) -> t().
put_metadata(Key, Value, Snap) when is_map(Snap) ->
    Meta = maps:get(metadata, Snap),
    Snap#{metadata := Meta#{Key => Value}}.

-spec map_state(fun((state()) -> state()), t()) -> t().
map_state(Fun, Snap) when is_map(Snap) ->
    State = maps:get(state, Snap),
    Snap#{state := Fun(State)}.
