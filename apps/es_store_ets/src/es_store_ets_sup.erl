-module(es_store_ets_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-spec init([]) -> {ok, {{one_for_one, 1, 5}, []}}.
init([]) ->
    %% The root owns the volatile tables. No child restart can replace them.
    case es_store_ets:open() of
        ok -> {ok, {{one_for_one, 1, 5}, []}};
        {error, Reason} -> exit(Reason)
    end.
