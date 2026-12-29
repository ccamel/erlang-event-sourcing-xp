-module(es_contract_stream).
-moduledoc "Stream sequences start at one. Only revisions may be zero.".

-export_type([id/0, sequence/0]).

-type id() :: es_contract_aggregate:identity().
-type sequence() :: pos_integer().
