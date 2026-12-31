-module(es_kernel_notification).
-moduledoc """
Optional wake-ups keyed by event store module. The projection application
supervises this service; the kernel and journal run without it. Membership
changes and publication requests are asynchronous: neither a consumer nor a
writer waits for the process group or for another consumer.

An `events_available` message is only a hint. Consumers must also poll the
journal, even after subscribing successfully.
""".

-behaviour(gen_server).

-export([start_link/0, subscribe/1, unsubscribe/1, notify/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-ifdef(TEST).
-export([monitor_subscribers/1]).
-endif.

-define(SCOPE, es_kernel_notification_pg).

-ifdef(TEST).
%% Observe registration without polling or making production joins synchronous.
monitor_subscribers(Source) ->
    pg:monitor(?SCOPE, Source).
-endif.

-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc """
Request wake-ups for the caller. Monitor the service incarnation so a consumer
can resubscribe after its loss. The caller owns the returned monitor.
""".
-spec subscribe(module()) -> {ok, reference()} | {error, unavailable}.
subscribe(Source) ->
    case whereis(?MODULE) of
        undefined ->
            {error, unavailable};
        Pid ->
            Ref = monitor(process, Pid),
            ok = gen_server:cast(Pid, {subscribe, Source, self()}),
            {ok, Ref}
    end.

-doc "Withdraw the caller's interest. Process death also removes membership.".
-spec unsubscribe(module()) -> ok.
unsubscribe(Source) ->
    gen_server:cast(?MODULE, {unsubscribe, Source, self()}).

-doc "Request a wake-up without waiting for the service, fan-out or delivery.".
-spec notify(module()) -> ok.
notify(Source) ->
    gen_server:cast(?MODULE, {notify, Source}).

%% The linked scope and dispatcher share a lifetime. Loss of membership must
%% invalidate the service monitors even if the scope stopped normally.
init([]) ->
    process_flag(trap_exit, true),
    case pg:start_link(?SCOPE) of
        {ok, Scope} -> {ok, Scope};
        {error, Reason} -> {stop, Reason}
    end.

handle_call(_Request, _From, Scope) ->
    {reply, {error, unknown_call}, Scope}.

handle_cast({subscribe, Source, Pid}, Scope) ->
    ok = pg:join(?SCOPE, Source, Pid),
    {noreply, Scope};
handle_cast({unsubscribe, Source, Pid}, Scope) ->
    _ = pg:leave(?SCOPE, Source, Pid),
    {noreply, Scope};
handle_cast({notify, Source}, Scope) ->
    lists:foreach(
        fun(Pid) -> erlang:send(Pid, events_available, [nosuspend, noconnect]) end,
        pg:get_members(?SCOPE, Source)
    ),
    {noreply, Scope}.

handle_info({'EXIT', Scope, Reason}, Scope) ->
    {stop, Reason, Scope};
handle_info(_Message, Scope) ->
    {noreply, Scope}.

terminate(_Reason, Scope) ->
    Ref = monitor(process, Scope),
    exit(Scope, shutdown),
    receive
        {'DOWN', Ref, process, Scope, _} -> ok
    after 1000 ->
        exit(Scope, kill),
        ok
    end.
