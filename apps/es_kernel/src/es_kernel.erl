-module(es_kernel).
-moduledoc """
Public API for the event sourcing kernel.

Provides the main interface for managing aggregate lifecycles and
dispatching commands in an event-sourced system. Abstracts the
underlying supervision and routing mechanisms behind a simple,
clean API.
""".

-export([
    dispatch/1
]).

-doc """
Dispatches a command to the appropriate aggregate instance.

The singleton aggregate manager routes the command by aggregate type and ID,
then relays the result. The caller waits for that result; the manager can route
other commands while an aggregate executes. Each aggregate processes its own
commands serially. Starting an aggregate and replaying its stream still happen
in the routing path.

The envelope is validated before routing. Only `data` reaches the domain.
A supplied `headers.expected_revision` must equal the applied revision;
otherwise the reply is `{failed, {precondition_failed, Expected, Actual}}`.

`{committed, Revision}` confirms publication, not completion of event application.
A retry of the original envelope returns `already_committed` before checking the
precondition. `accepted_noop` and `{rejected, Reason}` record no command ID.
`{failed, Reason}` rules out a new publication by this attempt; `{unknown, Cause}`
does not. Never change the ID when retrying the same intent.
""".
-spec dispatch(es_contract_command_envelope:t()) -> es_contract_command_outcome:t().
dispatch(Envelope) ->
    case es_contract_command_envelope:validate(Envelope) of
        ok ->
            case es_kernel_instance:current() of
                {ok, Instance} -> es_kernel_mgr_aggregate:dispatch(Instance, Envelope);
                {error, Reason} -> {failed, Reason}
            end;
        {error, Reason} ->
            {failed, {invalid_command_envelope, Reason}}
    end.
