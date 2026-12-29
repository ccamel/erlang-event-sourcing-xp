-module(es_contract_snapshot).
-moduledoc """
A disposable materialization of one stream at a revision. The domain state
is opaque to storage. `snapshot_version` states which domain behaviour can
restore it; the envelope itself is not a versioned message.
""".

-export([new/5, validate/1]).
-export_type([version/0, headers/0, t/0, t/1, t/2]).

-type version() :: pos_integer().

-type headers() :: #{
    stream_id := es_contract_stream:id(),
    revision := es_contract_aggregate:revision(),
    snapshot_version := version(),
    recorded_at := es_contract_envelope:timestamp()
}.

-type t(Metadata, State) :: es_contract_envelope:t(headers(), Metadata, State).
-type t(State) :: es_contract_envelope:t(headers(), State).
-type t() :: t(es_contract_aggregate:state()).

-doc "Stores validate the envelope; construction does not.".
-spec new(
    es_contract_stream:id(),
    es_contract_aggregate:revision(),
    version(),
    es_contract_envelope:timestamp(),
    State
) -> t(State).
new(StreamId, Revision, Version, RecordedAt, State) ->
    #{
        headers => #{
            stream_id => StreamId,
            revision => Revision,
            snapshot_version => Version,
            recorded_at => RecordedAt
        },
        metadata => #{},
        data => State
    }.

-spec validate(term()) ->
    ok | {error, invalid_snapshot_envelope | invalid_metadata | invalid_metadata_key}.
validate(
    #{
        headers := #{
            stream_id := {Type, _},
            revision := Revision,
            snapshot_version := Version,
            recorded_at := RecordedAt
        } = Headers,
        metadata := Metadata,
        data := _
    } = Snapshot
) when
    map_size(Snapshot) =:= 3,
    map_size(Headers) =:= 4,
    is_atom(Type),
    is_integer(Revision),
    Revision >= 0,
    is_integer(Version),
    Version > 0,
    is_integer(RecordedAt),
    RecordedAt >= 0
->
    es_contract_envelope:validate_metadata(Metadata);
validate(_) ->
    {error, invalid_snapshot_envelope}.
