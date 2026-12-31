-module(es_kernel_mgr_aggregate).
-moduledoc """
Resolve identities within one kernel instance. Only the resolver admits waiters
and publishes results. Each identity is either indexed, being discovered by
one temporary task, or absent. No command or worker lifetime depends on it.
""".

-behaviour(gen_server).
-export([start_link/3, resolve/3, init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([resolution_options/0, resolution_error/0]).

-type resolution_options() :: #{
    resolution_timeout := pos_integer(),
    max_waiters_per_resolution := pos_integer(),
    max_pending_resolutions := pos_integer()
}.
-type resolution_error() ::
    interaction_timeout
    | resolution_timeout
    | resolution_capacity_exceeded
    | waiter_capacity_exceeded
    | {resolver_unavailable, term()}
    | kernel_instance_changed
    | kernel_closing
    | {activation_failed, term()}
    | {rehydration_failed, es_kernel_aggregate:rehydration_error()}
    | {discovery_failed, term()}.
-type identity() :: es_contract_aggregate:identity().
-type waiter() :: {gen_server:from(), es_kernel_deadline:t(), reference() | undefined}.
-record(attempt, {
    task :: pid(),
    ref :: reference(),
    expiry :: integer(),
    timer :: reference(),
    waiters = #{} :: #{reference() => waiter()}
}).
-record(state, {
    id :: es_kernel_instance:id(),
    authority :: pid(),
    supervisor :: pid(),
    options :: es_kernel_aggregate:options(),
    policy :: resolution_options(),
    index = #{} :: #{identity() => {es_kernel_incarnation:t(), reference()}},
    monitors = #{} :: #{reference() => identity()},
    pending = #{} :: #{identity() => #attempt{}}
}).

-spec start_link(es_kernel_instance:id(), pid(), es_kernel_config:t()) -> gen_server:start_ret().
start_link(Id, Authority, Config) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, {self(), Id, Authority, Config}, []).

-spec resolve(es_kernel_instance:id(), es_contract_aggregate:identity(), es_kernel_deadline:t()) ->
    {ok, es_kernel_incarnation:t()} | {error, resolution_error()}.
resolve(InstanceId, Identity, Deadline) ->
    Request = gen_server:send_request(?MODULE, {resolve, InstanceId, Identity, Deadline}),
    Timeout = es_kernel_deadline:response_timeout(Deadline),
    case gen_server:receive_response(Request, Timeout) of
        {reply, Result} -> Result;
        timeout -> {error, interaction_timeout};
        {error, {Reason, _}} -> {error, {resolver_unavailable, Reason}}
    end.

init({Sup, Id, Authority, #{aggregate_options := Options, resolution_options := Policy}}) ->
    {ok, #state{
        id = Id, authority = Authority, supervisor = Sup, options = Options, policy = Policy
    }}.

handle_call({resolve, Id, _, _}, _, #state{id = Bound} = State) when Id =/= Bound ->
    {reply, {error, kernel_instance_changed}, State};
handle_call({resolve, _, Identity, Deadline}, From, State) ->
    maybe
        {ok, Instance} ?= current(State),
        false ?= es_kernel_deadline:expired(Deadline),
        lookup(Instance, Identity, {From, Deadline}, State)
    else
        true -> {reply, {error, interaction_timeout}, State};
        {error, _} = Error -> {reply, Error, State}
    end.

current(#state{id = Id, authority = Sup}) ->
    maybe
        {ok, Instance} ?= es_kernel_instance:current(),
        Id ?= es_kernel_instance:id(Instance),
        Sup ?= es_kernel_instance:aggregate_sup(Instance),
        {ok, Instance}
    else
        _ -> {error, kernel_closing}
    end.

lookup(Instance, Identity, Caller, #state{index = Index, monitors = Monitors} = State) ->
    case Index of
        #{Identity := {Incarnation, Ref}} ->
            case es_kernel_incarnation:retired(Incarnation) of
                false ->
                    {reply, {ok, Incarnation}, State};
                true ->
                    demonitor(Ref),
                    admit(Instance, Identity, Caller, State#state{
                        index = maps:remove(Identity, Index), monitors = maps:remove(Ref, Monitors)
                    })
            end;
        #{} ->
            admit(Instance, Identity, Caller, State)
    end.

admit(Instance, Identity, Caller, #state{pending = Pending} = State) ->
    case Pending of
        #{Identity := #attempt{expiry = Expiry} = Attempt} ->
            case es_kernel_deadline:expired(Expiry) of
                true ->
                    begin_resolution(Instance, Identity, Caller, expire(Identity, Attempt, State));
                false ->
                    join(Identity, Caller, Attempt, State)
            end;
        #{} ->
            begin_resolution(Instance, Identity, Caller, State)
    end.

begin_resolution(Instance, Identity, Caller, #state{pending = Pending, policy = Policy} = State) ->
    case map_size(Pending) >= maps:get(max_pending_resolutions, Policy) of
        true ->
            {reply, {error, resolution_capacity_exceeded}, State};
        false ->
            Expiry = es_kernel_deadline:new(maps:get(resolution_timeout, Policy)),
            Timer = erlang:start_timer(Expiry, self(), Identity, [{abs, true}]),
            Waiters = subscribe(Identity, Caller, Expiry, #{}),
            {noreply, launch(Instance, Identity, Expiry, Timer, Waiters, State)}
    end.

join(Identity, Caller, #attempt{waiters = Waiters, expiry = Expiry} = Attempt, State) ->
    Limit = maps:get(max_waiters_per_resolution, State#state.policy),
    %% A timer or DOWN may still be behind this request in the mailbox.
    Live =
        case map_size(Waiters) < Limit of
            true -> Waiters;
            false -> maps:filter(fun interested/2, Waiters)
        end,
    case map_size(Live) < Limit of
        true ->
            Next = Attempt#attempt{waiters = subscribe(Identity, Caller, Expiry, Live)},
            {noreply, put_attempt(Identity, Next, State)};
        false ->
            {reply, {error, waiter_capacity_exceeded}, State}
    end.

launch(Instance, Identity, Expiry, Timer, Waiters, State) ->
    #state{supervisor = Sup, options = Options} = State,
    case es_kernel_resolution_sup:start_task(Sup, Instance, Identity, Options, Expiry) of
        {ok, Pid} ->
            Ref = monitor(process, Pid, [{tag, {task_down, Identity}}]),
            Pid ! {discover, Ref},
            Attempt = #attempt{
                task = Pid, ref = Ref, expiry = Expiry, timer = Timer, waiters = Waiters
            },
            put_attempt(Identity, Attempt, State);
        {error, Reason} ->
            finish(Identity, Timer, Waiters, {error, {discovery_failed, Reason}}, State)
    end.

put_attempt(Identity, Attempt, #state{pending = Pending} = State) ->
    State#state{pending = Pending#{Identity => Attempt}}.

handle_cast(_Msg, State) -> {noreply, State}.

handle_info({resolved, Identity, Ref, Result}, State) ->
    {noreply, complete(Identity, Ref, Result, State)};
handle_info({{task_down, Identity}, Ref, process, _, Reason}, State) ->
    {noreply, complete(Identity, Ref, {error, {discovery_failed, Reason}}, State)};
handle_info({timeout, Timer, Identity}, #state{pending = Pending} = State) ->
    case Pending of
        #{Identity := #attempt{timer = Timer} = Attempt} ->
            {noreply, expire(Identity, Attempt, State)};
        #{} ->
            {noreply, State}
    end;
handle_info({{waiter_down, Identity}, Ref, process, _, _}, State) ->
    {noreply, withdraw(Identity, Ref, State)};
handle_info({waiter_expired, Identity, Ref}, State) ->
    {noreply, withdraw(Identity, Ref, State)};
handle_info({'DOWN', Ref, process, _, _}, #state{index = Index, monitors = Monitors} = State) ->
    case maps:take(Ref, Monitors) of
        {Identity, Rest} ->
            {noreply, State#state{index = maps:remove(Identity, Index), monitors = Rest}};
        error ->
            {noreply, State}
    end;
handle_info(_, State) ->
    {noreply, State}.

complete(Identity, Ref, Result, #state{pending = Pending} = State) ->
    case Pending of
        #{Identity := #attempt{ref = Ref, expiry = Expiry} = Attempt} ->
            demonitor(Ref),
            case es_kernel_deadline:expired(Expiry) of
                true -> close(Identity, Attempt, {error, resolution_timeout}, State);
                false -> publish(Identity, Attempt, Result, State)
            end;
        #{} ->
            State
    end.

publish(Identity, Attempt, Result, State) ->
    maybe
        {ok, Instance} ?= current(State),
        {ok, Incarnation} ?= Result,
        case es_kernel_incarnation:retired(Incarnation) of
            true ->
                %% The task finished before retirement, but the resolver did
                %% not publish yet. Only the task and its correlation change.
                #attempt{expiry = Expiry, timer = Timer, waiters = Waiters} = Attempt,
                launch(Instance, Identity, Expiry, Timer, Waiters, State);
            false ->
                Ref = es_kernel_incarnation:monitor(Incarnation),
                Index = (State#state.index)#{Identity => {Incarnation, Ref}},
                Monitors = (State#state.monitors)#{Ref => Identity},
                close(Identity, Attempt, Result, State#state{index = Index, monitors = Monitors})
        end
    else
        {error, _} = Error -> close(Identity, Attempt, Error, State)
    end.

expire(Identity, #attempt{task = Pid, ref = Ref} = Attempt, State) ->
    demonitor(Ref),
    exit(Pid, kill),
    close(Identity, Attempt, {error, resolution_timeout}, State).

close(Identity, #attempt{timer = Timer, waiters = Waiters}, Result, State) ->
    finish(Identity, Timer, Waiters, Result, State).

finish(Identity, Timer, Waiters, Result, #state{pending = Pending} = State) ->
    cancel(Timer),
    maps:foreach(
        fun(Ref, {From, Deadline, _} = Waiter) ->
            release(Ref, Waiter),
            case es_kernel_deadline:expired(Deadline) of
                false -> gen_server:reply(From, Result);
                true -> ok
            end
        end,
        Waiters
    ),
    State#state{pending = maps:remove(Identity, Pending)}.

subscribe(Identity, {{Pid, _} = From, Deadline}, Expiry, Waiters) ->
    Ref = monitor(process, Pid, [{tag, {waiter_down, Identity}}]),
    Timer =
        case Deadline =/= infinity andalso Deadline < Expiry of
            true ->
                erlang:send_after(Deadline, self(), {waiter_expired, Identity, Ref}, [{abs, true}]);
            false ->
                undefined
        end,
    Waiters#{Ref => {From, Deadline, Timer}}.

interested(Ref, {{Pid, _}, Deadline, _} = Waiter) ->
    case not es_kernel_deadline:expired(Deadline) andalso is_process_alive(Pid) of
        true ->
            true;
        false ->
            release(Ref, Waiter),
            false
    end.

withdraw(Identity, Ref, #state{pending = Pending} = State) ->
    case Pending of
        #{Identity := #attempt{waiters = #{Ref := Waiter} = Waiters} = Attempt} ->
            release(Ref, Waiter),
            %% Losing the last subscriber does not cancel the shared attempt.
            put_attempt(Identity, Attempt#attempt{waiters = maps:remove(Ref, Waiters)}, State);
        #{} ->
            State
    end.

release(Ref, {_, _, Timer}) ->
    demonitor(Ref),
    cancel(Timer).

cancel(undefined) -> ok;
cancel(Timer) -> ok = erlang:cancel_timer(Timer, [{async, true}, {info, false}]).
