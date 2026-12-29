-module(es_contract_envelope).
-moduledoc "Kernel headers, application-owned metadata and the transported data.".

-export([validate_metadata/1]).
-export_type([timestamp/0, metadata_key/0, metadata_value/0, metadata/0, t/2, t/3]).

-type timestamp() :: non_neg_integer().
-type metadata_key() :: atom() | binary().
-type metadata_value() :: term().
-type metadata() :: #{metadata_key() => metadata_value()}.

-type t(Headers, Metadata, Data) :: #{
    headers := Headers,
    metadata := Metadata,
    data := Data
}.
-type t(Headers, Data) :: t(Headers, metadata(), Data).

-spec validate_metadata(term()) -> ok | {error, invalid_metadata | invalid_metadata_key}.
validate_metadata(Metadata) when is_map(Metadata) ->
    maps:fold(
        fun
            (Key, _, Acc) when is_atom(Key); is_binary(Key) -> Acc;
            (_, _, _) -> {error, invalid_metadata_key}
        end,
        ok,
        Metadata
    );
validate_metadata(_) ->
    {error, invalid_metadata}.
