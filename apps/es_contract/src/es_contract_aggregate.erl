-module(es_contract_aggregate).
-moduledoc "Decide commands and apply current event messages, never persistence envelopes.".

-export_type([type/0, id/0, identity/0, revision/0, state/0, rejection/0, decision/0]).

-type type() :: atom().
-type id() :: term().
-type identity() :: {type(), id()}.
-type revision() :: non_neg_integer().
-type state() :: term().
-type rejection() :: term().
-type decision() ::
    {accepted, [es_contract_event:t()]}
    | {rejected, rejection()}.

-callback init() -> state().

-callback handle_command(es_contract_command:t(), state()) -> decision().

-callback apply_event(es_contract_event:t(), state()) -> state().

-callback snapshot_version() -> es_contract_snapshot:version().

-optional_callbacks([snapshot_version/0]).
