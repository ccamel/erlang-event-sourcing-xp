-module(es_contract_command_outcome).
-moduledoc """
What the caller knows about one command attempt. Only `committed` confirms a
new publication; `already_committed` reports membership without a revision.
Neither a rejection nor an accepted no-op records the ID. `failed` rules out
publication by this attempt; `unknown` does not. Retry the same intent with
the original envelope, never a new command ID.
""".

-export_type([failure/0, uncertainty/0, t/0]).

-type failure() ::
    {invalid_dispatch_options, term()}
    | {invalid_command_envelope, term()}
    | kernel_unavailable
    | {resolution_failed, term()}
    | interaction_timeout
    | incarnation_mismatch
    | {aggregate_identity_mismatch, Expected :: es_contract_aggregate:identity(),
        Actual :: es_contract_aggregate:identity()}
    | {precondition_failed, Expected :: es_contract_aggregate:revision(),
        Actual :: es_contract_aggregate:revision()}
    | {command_lookup_failed, es_contract_event_store:read_error()}
    | {execution_failed, es_contract_domain:failure()}
    | {event_validation_failed, Index :: pos_integer(), es_contract_event_schema:validation_error()}
    | {invalid_batch, term()}
    | {wrong_expected_revision, Expected :: es_contract_aggregate:revision(),
        Actual :: es_contract_aggregate:revision()}
    | {storage_failure, term()}.

-type uncertainty() :: {append, term()} | {transmission, term()}.

-type t() ::
    {committed, es_contract_aggregate:revision()}
    | already_committed
    | accepted_noop
    | {rejected, es_contract_aggregate:rejection()}
    | {failed, failure()}
    | {unknown, uncertainty()}.
