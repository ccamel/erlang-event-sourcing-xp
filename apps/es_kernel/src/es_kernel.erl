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
otherwise the reply is `{error, {precondition_failed, Expected, Actual}}`.

Function returns `ok` on success, or `{error, Reason}` if routing or execution fails.
If the target stream already contains events for the command ID, returns `ok`
before checking the precondition. Reuse the original envelope unchanged for retries.
Unrelated version conflicts return
`{error, {wrong_expected_sequence, Expected, Actual}}` after catching up to committed
events; the aggregate does not retry the command automatically.
""".
-spec dispatch(es_contract_command_envelope:t()) -> ok | {error, term()}.
dispatch(Envelope) ->
    es_kernel_mgr_aggregate:dispatch(es_kernel_mgr_aggregate, Envelope).
