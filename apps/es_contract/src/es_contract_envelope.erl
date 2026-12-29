-module(es_contract_envelope).
-moduledoc "Kernel headers, application-owned metadata and the transported data.".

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
