-module(es_store_postgres_pool).
-moduledoc false.
-behaviour(gen_server).

-export([start_link/1, run/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(MAX_CONNECTIONS, 4).
-record(state, {
    connect :: fun((boolean()) -> {ok, pid()} | {error, term()}),
    initialized = false :: boolean(),
    idle = [] :: [pid()],
    loans = #{} :: #{reference() => pid()},
    waiting = queue:new() :: queue:queue(gen_server:from())
}).

-spec start_link(fun((boolean()) -> {ok, pid()} | {error, term()})) -> gen_server:start_ret().
start_link(Connect) ->
    gen_server:start_link({local, es_store_postgres}, ?MODULE, Connect, []).

%% Only a request for a socket crosses the manager's mailbox. The continuation
%% (including any COMMIT) lives exclusively on the borrower's stack.
-spec run(fun((pid()) -> term())) -> term().
run(Fun) ->
    try gen_server:call(es_store_postgres, checkout, infinity) of
        {ok, Manager, Ref, Connection} ->
            borrow(Manager, Ref, Connection, Fun);
        {error, Reason} ->
            {error, {storage_failure, Reason}}
    catch
        exit:Reason -> {error, {storage_failure, Reason}}
    end.

borrow(Manager, Ref, Connection, Fun) ->
    try Fun(Connection) of
        Result ->
            gen_server:cast(Manager, {release, Ref, clean}),
            Result
    catch
        throw:{Kind, _} = Failure when Kind =:= storage_failure; Kind =:= outcome_unknown ->
            gen_server:cast(Manager, {release, Ref, discard}),
            {error, Failure};
        exit:Reason ->
            gen_server:cast(Manager, {release, Ref, discard}),
            {error, {storage_failure, Reason}};
        Class:Reason:Stack ->
            gen_server:cast(Manager, {release, Ref, discard}),
            erlang:raise(Class, Reason, Stack)
    end.

init(Connect) ->
    %% epgsql links the socket to the process that opens it. A manager crash
    %% destroys every socket, but a socket failure must not kill other loans.
    process_flag(trap_exit, true),
    {ok, #state{connect = Connect}}.

handle_call(checkout, From, State) ->
    {noreply, checkout(From, State)}.

handle_cast({release, Ref, Status}, State) ->
    {noreply, release(Ref, Status, State)}.

handle_info({'DOWN', Ref, process, _, _}, State) ->
    {noreply, release(Ref, discard, State)};
handle_info({'EXIT', Connection, _}, #state{idle = Idle} = State) ->
    {noreply, State#state{idle = lists:delete(Connection, Idle)}};
handle_info(_, State) ->
    {noreply, State}.

terminate(_, #state{idle = Idle, loans = Loans}) ->
    lists:foreach(fun discard/1, Idle ++ maps:values(Loans)).

checkout(From, #state{idle = [C | Rest]} = State) ->
    grant(From, C, State#state{idle = Rest});
checkout(From, #state{loans = Loans, waiting = Waiting} = State) when
    map_size(Loans) >= ?MAX_CONNECTIONS
->
    State#state{waiting = queue:in(From, Waiting)};
checkout(From, #state{connect = Connect, initialized = Initialized} = State) ->
    try Connect(Initialized) of
        {ok, C} ->
            grant(From, C, State#state{initialized = true});
        {error, _} = Error ->
            gen_server:reply(From, Error),
            serve_next(State)
    catch
        exit:Reason ->
            gen_server:reply(From, {error, Reason}),
            serve_next(State)
    end.

grant({Borrower, _} = From, C, #state{loans = Loans} = State) ->
    Ref = monitor(process, Borrower),
    gen_server:reply(From, {ok, self(), Ref, C}),
    State#state{loans = Loans#{Ref => C}}.

release(Ref, Status, #state{loans = Loans, idle = Idle} = State) ->
    case maps:take(Ref, Loans) of
        {C, Remaining} ->
            _ = demonitor(Ref, [flush]),
            Available =
                case Status =:= clean andalso is_process_alive(C) of
                    true ->
                        [C | Idle];
                    false ->
                        discard(C),
                        Idle
                end,
            serve_next(State#state{idle = Available, loans = Remaining});
        error ->
            State
    end.

serve_next(#state{waiting = Waiting} = State) ->
    case queue:out(Waiting) of
        {empty, _} -> State;
        {{value, From}, Rest} -> checkout(From, State#state{waiting = Rest})
    end.

discard(C) ->
    exit(C, kill).
