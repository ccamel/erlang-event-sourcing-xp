-module(es_kernel_snapshot_tasks).
-moduledoc """
Admission for optional snapshot work. No waiting list: only an admitted task
receives the operation, directly from its worker. A slot belongs to the task
until exit, even if the worker dies or abandons the result first.
""".

-behaviour(gen_server).
-export([start_link/2, run/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    id :: es_kernel_instance:id(),
    limit :: pos_integer(),
    tasks = #{} :: #{pid() => reference()}
}).

-spec start_link(es_kernel_instance:id(), pos_integer()) -> gen_server:start_ret().
start_link(Id, Limit) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, {Id, Limit}, []).

-spec run(es_kernel_instance:id(), integer(), fun(() -> Result)) ->
    Result | {error, snapshot_timeout | capacity_exceeded | unavailable | {task_down, term()}}.
run(Id, Deadline, Operation) ->
    Request = gen_server:send_request(?MODULE, {admit, Id, Deadline}),
    case gen_server:receive_response(Request, {abs, Deadline}) of
        {reply, {ok, Task}} -> execute(Task, Deadline, Operation);
        {reply, {error, _} = Error} -> Error;
        {error, _} -> {error, unavailable};
        timeout -> {error, snapshot_timeout}
    end.

execute(Task, Deadline, Operation) ->
    Ref = monitor(process, Task, [{alias, reply_demonitor}]),
    Task ! {run, Ref, Operation},
    receive
        {Ref, Result} ->
            case es_kernel_deadline:expired(Deadline) of
                true -> {error, snapshot_timeout};
                false -> Result
            end;
        {'DOWN', Ref, process, Task, Reason} ->
            {error, {task_down, Reason}}
    after es_kernel_deadline:remaining(Deadline) ->
        demonitor(Ref, [flush]),
        exit(Task, kill),
        receive
            {Ref, _} -> ok
        after 0 -> ok
        end,
        {error, snapshot_timeout}
    end.

init({Id, Limit}) ->
    process_flag(trap_exit, true),
    {ok, #state{id = Id, limit = Limit}}.

handle_call(
    {admit, Id, Deadline}, {Owner, _}, #state{id = Id, tasks = Tasks, limit = Limit} = State
) ->
    case es_kernel_deadline:expired(Deadline) of
        true ->
            {reply, {error, snapshot_timeout}, State};
        false when map_size(Tasks) >= Limit ->
            {reply, {error, capacity_exceeded}, State};
        false ->
            Task = proc_lib:spawn_link(fun() -> await_operation(Deadline) end),
            Ref = monitor(process, Owner, [{tag, {owner_down, Task}}]),
            {reply, {ok, Task}, State#state{tasks = Tasks#{Task => Ref}}}
    end;
handle_call({admit, _, _}, _, State) ->
    {reply, {error, unavailable}, State}.

handle_cast(_, State) -> {noreply, State}.

handle_info({{owner_down, Task}, Ref, process, _, _}, #state{tasks = Tasks} = State) when
    map_get(Task, Tasks) =:= Ref
->
    exit(Task, kill),
    {noreply, State};
handle_info({'EXIT', Task, _}, #state{tasks = Tasks} = State) when is_map_key(Task, Tasks) ->
    {Ref, Rest} = maps:take(Task, Tasks),
    demonitor(Ref, [flush]),
    {noreply, State#state{tasks = Rest}};
handle_info(_, State) ->
    {noreply, State}.

%% The admission reply may itself be abandoned. Never start a late operation.
await_operation(Deadline) ->
    receive
        {run, Ref, Operation} ->
            case es_kernel_deadline:expired(Deadline) of
                true -> Ref ! {Ref, {error, snapshot_timeout}};
                false -> Ref ! {Ref, Operation()}
            end
    after es_kernel_deadline:remaining(Deadline) -> ok
    end.
