-module(es_kernel_shutdown).
-moduledoc """
Close admission before taking the supervisor's one-time inventory. Retirement
confirms quiescence, not process death. Only the latter permits succession
without a recovery scan, independently of the drain counters.
""".

-export([prepare/2, terminated/2]).
-export_type([completion/0, observations/0, drain_result/0, drain_error/0, result/0]).

-type completion() :: completed | timeout.
-type observations() :: #{
    confirmed := non_neg_integer(),
    unconfirmed := non_neg_integer(),
    pending := non_neg_integer()
}.
-type drain_result() :: #{completion := completion(), observations := observations()}.
-type drain_error() :: {activation_barrier_failed, term()}.
-type result() :: {ok, drain_result()} | {error, drain_error()}.

-spec prepare(es_kernel_instance:t(), integer()) ->
    {ok, drain_result(), [pid()]} | {error, drain_error()}.
prepare(Instance, Deadline) ->
    ok = es_kernel_instance:close(Instance),
    Sup = es_kernel_instance:aggregate_sup(Instance),
    case inventory(Sup, Deadline) of
        {ok, Workers} ->
            Request = {retire, es_kernel_instance:id(Instance)},
            Result = send(Workers, Request, Deadline, gen_server:reqids_new()),
            {ok, Result, Workers};
        {error, Reason} ->
            {error, {activation_barrier_failed, Reason}}
    end.

%% which_children/1 waits indefinitely. Keep the call and the potentially
%% large child specs out of the lifecycle owner's mailbox.
inventory(Sup, Deadline) ->
    Token = alias([reply]),
    {Helper, Ref} = spawn_monitor(fun() ->
        Children = supervisor:which_children(Sup),
        Token ! {Token, lists:map(fun worker/1, Children)}
    end),
    try
        receive
            {Token, Workers} ->
                case {es_kernel_deadline:expired(Deadline), is_process_alive(Sup)} of
                    {true, _} -> {error, timeout};
                    {false, false} -> {error, noproc};
                    {false, true} -> {ok, Workers}
                end;
            {'DOWN', Ref, process, Helper, Reason} ->
                {error, Reason}
        after es_kernel_deadline:remaining(Deadline) ->
            exit(Helper, kill),
            {error, timeout}
        end
    after
        demonitor(Ref, [flush]),
        unalias(Token),
        receive
            {Token, _} -> ok
        after 0 -> ok
        end
    end.

worker({_, Pid, worker, _}) when is_pid(Pid), node(Pid) =:= node() -> Pid;
worker(_) -> exit(invalid_inventory).

send([], _, Deadline, Requests) ->
    observe(Requests, Deadline, 0, 0, 0, #{});
send([Pid | Rest] = Workers, Request, Deadline, Requests) ->
    case es_kernel_deadline:expired(Deadline) of
        true ->
            observe(Requests, Deadline, 0, 0, length(Workers), #{});
        false ->
            Next = gen_server:send_request(Pid, Request, Pid, Requests),
            send(Rest, Request, Deadline, Next)
    end.

%% OTP consumes replies and DOWNs in signal order and abandons the whole
%% request collection on timeout. Never wait for death after confirmation.
observe(Requests, Deadline, Confirmed, Unconfirmed, Pending, Refused) ->
    Timeout = es_kernel_deadline:response_timeout(Deadline),
    case gen_server:receive_response(Requests, Timeout, true) of
        {{reply, retired}, _, Rest} ->
            observe(Rest, Deadline, Confirmed + 1, Unconfirmed, Pending, Refused);
        {{error, {_, Pid}}, Pid, Rest} ->
            observe(Rest, Deadline, Confirmed, Unconfirmed + 1, Pending, Refused);
        {{reply, _Refusal}, Pid, Rest} ->
            %% A refusal consumes the request monitor but proves neither
            %% retirement nor death. Only termination can settle this entry.
            Next = Refused#{monitor(process, Pid) => Pid},
            observe(Rest, Deadline, Confirmed, Unconfirmed, Pending, Next);
        no_request ->
            finish(Refused, Deadline, Confirmed, Unconfirmed, Pending);
        timeout ->
            Left = Pending + gen_server:reqids_size(Requests),
            finish(Refused, Deadline, Confirmed, Unconfirmed, Left)
    end.

finish(Refused, _, Confirmed, Unconfirmed, Pending) when map_size(Refused) =:= 0 ->
    result(Confirmed, Unconfirmed, Pending);
finish(Refused, Deadline, Confirmed, Unconfirmed, Pending) ->
    receive
        {'DOWN', Ref, process, Pid, _} when map_get(Ref, Refused) =:= Pid ->
            finish(maps:remove(Ref, Refused), Deadline, Confirmed, Unconfirmed + 1, Pending)
    after es_kernel_deadline:remaining(Deadline) ->
        maps:foreach(fun(Ref, _) -> demonitor(Ref, [flush]) end, Refused),
        result(Confirmed, Unconfirmed, Pending + map_size(Refused))
    end.

result(Confirmed, Unconfirmed, Pending) ->
    Completion =
        case Pending of
            0 -> completed;
            _ -> timeout
        end,
    Counts = #{confirmed => Confirmed, unconfirmed => Unconfirmed, pending => Pending},
    #{completion => Completion, observations => Counts}.

-doc "Non-waiting termination proof after OTP has stopped the tree.".
-spec terminated(es_kernel_instance:t(), [pid()]) -> boolean().
terminated(Instance, Workers) ->
    not is_process_alive(es_kernel_instance:aggregate_sup(Instance)) andalso
        not lists:any(fun erlang:is_process_alive/1, Workers).
