-module(es_kernel_incarnation).
-moduledoc """
One local activation. Its owner alone can publish retirement, at quiescence.
The PID addresses the worker; the ID prevents a reused PID executing a stale
request. The shared witness survives the worker for as long as a caller needs it.
""".

-export([new/0, id/1, retired/1, retire/1, monitor/1, execute/3]).
-export_type([id/0, t/0, transmission_result/0, transmission_error/0]).

-type id() :: reference().
-record(incarnation, {
    id :: id(),
    pid :: pid(),
    witness :: atomics:atomics_ref()
}).
-opaque t() :: #incarnation{}.
-type transmission_result() ::
    {ok, es_contract_command_outcome:t()} | retired | {error, transmission_error()}.
-type transmission_error() :: timeout | {worker_down, term()}.

-spec new() -> t().
new() ->
    #incarnation{id = make_ref(), pid = self(), witness = atomics:new(1, [])}.

-spec id(t()) -> id().
id(#incarnation{id = Id}) -> Id.

-spec retired(t()) -> boolean().
retired(#incarnation{witness = Witness}) -> atomics:get(Witness, 1) =:= 1.

-spec retire(t()) -> ok.
retire(#incarnation{pid = Pid, witness = Witness}) when Pid =:= self() ->
    atomics:put(Witness, 1, 1).

-spec monitor(t()) -> reference().
monitor(#incarnation{pid = Pid}) -> erlang:monitor(process, Pid).

-doc """
Transmit once. Only `retired` proves non-execution and permits renewal.
After a timeout the wait has been abandoned: a later witness proves nothing.
""".
-spec execute(t(), es_contract_command_envelope:t(), es_kernel_deadline:t()) ->
    transmission_result().
execute(Incarnation, Envelope, Deadline) ->
    case retired(Incarnation) of
        true -> retired;
        false -> transmit(Incarnation, Envelope, Deadline)
    end.

transmit(#incarnation{id = Id, pid = Pid} = Incarnation, Envelope, Deadline) ->
    case es_kernel_deadline:expired(Deadline) of
        true ->
            {ok, {failed, interaction_timeout}};
        false ->
            Request = gen_server:send_request(Pid, {execute, Id, Envelope}),
            %% The worker replies directly before voluntary retirement. Let OTP
            %% consume that reply before its DOWN, even if both are queued.
            Timeout = es_kernel_deadline:response_timeout(Deadline),
            case gen_server:receive_response(Request, Timeout) of
                {reply, Outcome} -> {ok, Outcome};
                timeout -> {error, timeout};
                {error, {Reason, Pid}} -> down(Incarnation, Reason)
            end
    end.

down(Incarnation, Reason) ->
    case retired(Incarnation) of
        true -> retired;
        false -> {error, {worker_down, Reason}}
    end.
