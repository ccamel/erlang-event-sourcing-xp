-module(es_store_ets_app).
-behaviour(application).

-export([start/2, prep_stop/1, stop/1]).

-spec start(application:start_type(), term()) -> {ok, pid()} | {error, term()}.
start(_StartType, _Args) ->
    es_store_ets_sup:start_link().

%% OTP also calls prep_stop after an unexpected root exit. In that case
%% retain the lost journal identity until an explicit stop/0.
-spec prep_stop(term()) -> ok.
prep_stop(_) ->
    case whereis(es_store_ets_sup) of
        undefined -> ok;
        _ -> es_store_ets:close()
    end.

-spec stop(term()) -> ok.
stop(_State) ->
    ok.
