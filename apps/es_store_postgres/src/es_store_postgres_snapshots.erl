-module(es_store_postgres_snapshots).
-moduledoc false.
-behaviour(gen_server).

-export([start_link/1, query/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(MAX_SESSIONS, 32).
-define(MAX_IDLE, 4).

-type connect() :: fun(() -> {ok, pid()} | {error, term()}).
-record(state, {
    connect :: connect(),
    idle = [] :: [pid()],
    busy = #{} :: #{pid() => gen_server:from()}
}).

-spec start_link(connect()) -> gen_server:start_ret().
start_link(Connect) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Connect, []).

-spec query(string(), [term()]) -> epgsql_cmd_equery:response() | {error, term()}.
query(Sql, Params) ->
    Request = gen_server:send_request(?MODULE, {query, Sql, Params}),
    case gen_server:receive_response(Request, infinity) of
        {reply, Result} -> Result;
        {error, {Reason, _}} -> {error, Reason}
    end.

init(Connect) ->
    process_flag(trap_exit, true),
    {ok, #state{connect = Connect}}.

%% Admission never waits for a connection or a statement. Each linked worker
%% owns its socket from connect through schema creation and query completion.
%% Dropping a socket need not cancel SQL. On borrower death leave its worker
%% and socket in place, charging the slot until the server responds.
handle_call(Request, From, #state{idle = [Worker | Rest]} = State) ->
    dispatch(Worker, Request, From, State#state{idle = Rest});
handle_call(_, _, #state{busy = Busy} = State) when map_size(Busy) >= ?MAX_SESSIONS ->
    {reply, {error, capacity_exceeded}, State};
handle_call(Request, From, #state{connect = Connect} = State) ->
    Manager = self(),
    Worker = proc_lib:spawn_link(fun() -> open(Manager, Connect) end),
    dispatch(Worker, Request, From, State).

dispatch(Worker, Request, From, #state{busy = Busy} = State) ->
    gen_server:cast(Worker, Request),
    {noreply, State#state{busy = Busy#{Worker => From}}}.

handle_cast({query, Sql, Params}, {session, Manager, C} = State) ->
    case epgsql:equery(C, Sql, Params) of
        {error, Reason} ->
            {stop, {shutdown, Reason}, State};
        Result ->
            Manager ! {done, self(), Result},
            {noreply, State}
    end;
handle_cast(_, State) ->
    {noreply, State}.

handle_info({done, Worker, Result}, #state{idle = Idle, busy = Busy} = State) ->
    {From, Rest} = maps:take(Worker, Busy),
    gen_server:reply(From, Result),
    case length(Idle) < ?MAX_IDLE of
        true ->
            {noreply, State#state{idle = [Worker | Idle], busy = Rest}};
        false ->
            exit(Worker, shutdown),
            {noreply, State#state{busy = Rest}}
    end;
handle_info({'EXIT', Worker, Reason}, #state{idle = Idle, busy = Busy} = State) ->
    case maps:take(Worker, Busy) of
        {From, Rest} ->
            gen_server:reply(From, {error, failure(Reason)}),
            {noreply, State#state{busy = Rest}};
        error ->
            {noreply, State#state{idle = lists:delete(Worker, Idle)}}
    end;
handle_info(_, State) ->
    {noreply, State}.

failure({shutdown, Reason}) -> Reason;
failure(Reason) -> Reason.

open(Manager, Connect) ->
    case Connect() of
        {ok, C} -> gen_server:enter_loop(?MODULE, [], {session, Manager, C});
        {error, Reason} -> exit({shutdown, Reason})
    end.
