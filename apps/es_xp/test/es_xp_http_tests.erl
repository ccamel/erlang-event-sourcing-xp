-module(es_xp_http_tests).

-include_lib("eunit/include/eunit.hrl").

http_api_test_() ->
    {setup, fun start/0, fun stop/1, fun http_api/1}.

start() ->
    ok = application:load(es_xp),
    ok = application:set_env(es_xp, http_port, 0),
    {ok, Started} = application:ensure_all_started([inets, es_store_ets, es_xp]),
    {ranch:get_port(es_xp_http_listener), Started}.

stop({_Port, Started}) ->
    lists:foreach(fun application:stop/1, lists:reverse(Started)),
    ok = application:unset_env(es_xp, http_port).

http_api({Port, _Started}) ->
    [
        ?_assertEqual({200, #{<<"status">> => <<"ok">>}}, get(Port, "/healthz")),
        %% Before any event is projected, the view has no position yet.
        ?_assertEqual(
            {200, #{<<"id">> => <<"999">>, <<"balance">> => 0, <<"position">> => null}},
            get(Port, "/api/accounts/999")
        ),
        ?_assertEqual(
            {200, #{<<"ok">> => true}},
            post(Port, "/api/accounts/123/deposit", <<"{\"amount\":100}">>)
        ),
        ?_test(wait_for_balance(Port, 100, 0)),
        ?_assertEqual(
            {422, #{<<"error">> => <<"insufficient_funds">>}},
            post(Port, "/api/accounts/123/withdraw", <<"{\"amount\":101}">>)
        ),
        ?_assertEqual(
            {400, #{<<"error">> => <<"invalid_request">>}},
            post(Port, "/api/accounts/123/deposit", <<"{\"amount\":\"100\"}">>)
        ),
        ?_test(http_conflict(Port))
    ].

http_conflict(Port) ->
    Store = es_kernel_app:get_store_context(),
    Stream = {bank_account, <<"123">>},
    Command = es_contract_command_envelope:new(
        Stream, es_contract_command:new(deposit, 1, #{amount => 50})
    ),
    Event = es_contract_event_envelope:new(
        Command,
        2,
        erlang:system_time(millisecond),
        es_contract_event:new(deposited, 1, #{amount => 50})
    ),
    ?assertEqual({ok, 2}, es_kernel_store:append(Store, Stream, 1, [Event])),
    ?assertEqual(
        {409, #{
            <<"error">> => <<"wrong_expected_sequence">>, <<"expected">> => 1, <<"actual">> => 2
        }},
        post(Port, "/api/accounts/123/deposit", <<"{\"amount\":5}">>)
    ),
    ?assertEqual(
        {200, #{<<"ok">> => true}},
        post(Port, "/api/accounts/123/deposit", <<"{\"amount\":5}">>)
    ),
    wait_for_balance(Port, 155, 2).

%% Reads are eventually consistent: poll until the projection reaches the write.
wait_for_balance(Port, Balance, Position) ->
    wait_for_balance(Port, Balance, Position, 20).

wait_for_balance(Port, Balance, Position, 0) ->
    ?assertEqual(
        {200, #{<<"id">> => <<"123">>, <<"balance">> => Balance, <<"position">> => Position}},
        get(Port, "/api/accounts/123")
    );
wait_for_balance(Port, Balance, Position, AttemptsLeft) ->
    case get(Port, "/api/accounts/123") of
        {200, #{<<"id">> := <<"123">>, <<"balance">> := Balance, <<"position">> := Position}} ->
            ok;
        _ ->
            timer:sleep(20),
            wait_for_balance(Port, Balance, Position, AttemptsLeft - 1)
    end.

get(Port, Path) ->
    {ok, {{_Version, Status, _Reason}, _Headers, Body}} = httpc:request(
        get, {url(Port, Path), []}, [], [{body_format, binary}]
    ),
    {Status, json:decode(Body)}.

post(Port, Path, Body) ->
    {ok, {{_Version, Status, _Reason}, _Headers, ResponseBody}} = httpc:request(
        post,
        {url(Port, Path), [], "application/json", Body},
        [],
        [{body_format, binary}]
    ),
    {Status, json:decode(ResponseBody)}.

url(Port, Path) ->
    lists:flatten(io_lib:format("http://127.0.0.1:~B~s", [Port, Path])).
