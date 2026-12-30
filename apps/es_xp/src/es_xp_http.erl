-module(es_xp_http).
-moduledoc """
HTTP API for the event-sourcing example.

Successful commands return `ok: true` and an `outcome`. Only `committed`
includes the new account revision. The balance projection may still lag.
`outcome_unknown` means the command may have committed; do not blindly
repeat the POST, as each request creates a new command ID.
""".

-behaviour(cowboy_handler).
-behaviour(gen_server).

-export([
    start_link/0,
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3,
    init/2
]).

-ifdef(TEST).
-export([dispatch_response/1]).
-endif.

-define(LISTENER, es_xp_http_listener).

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link(?MODULE, [], []).

init([]) ->
    Dispatch = cowboy_router:compile([
        {'_', [
            {"/healthz", ?MODULE, health},
            {"/api/accounts/:id", ?MODULE, account},
            {"/api/accounts/:id/deposit", ?MODULE, deposit},
            {"/api/accounts/:id/withdraw", ?MODULE, withdraw}
        ]}
    ]),
    case
        cowboy:start_clear(
            ?LISTENER,
            [{ip, {0, 0, 0, 0}}, {port, port()}],
            #{env => #{dispatch => Dispatch}}
        )
    of
        {ok, _Pid} ->
            {ok, #{}};
        {error, Reason} ->
            {stop, Reason}
    end.

handle_call(_Request, _From, State) ->
    {reply, {error, unsupported}, State}.

handle_cast(_Request, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    _ = cowboy:stop_listener(?LISTENER),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

init(Req0, Handler) ->
    case cowboy_req:method(Req0) of
        <<"OPTIONS">> ->
            {ok, reply_options(Req0), Handler};
        <<"GET">> ->
            {ok, handle_get(Handler, Req0), Handler};
        <<"POST">> ->
            {ok, handle_post(Handler, Req0), Handler};
        _ ->
            {ok, reply_json(405, #{error => <<"method_not_allowed">>}, Req0), Handler}
    end.

handle_get(health, Req0) ->
    reply_json(200, #{status => <<"ok">>}, Req0);
handle_get(account, Req0) ->
    AccountId = cowboy_req:binding(id, Req0),
    {ok, Balance, Position} = es_xp_balance_view:balance(AccountId),
    reply_json(
        200,
        #{id => AccountId, balance => Balance, position => projection_position(Position)},
        Req0
    );
handle_get(_, Req0) ->
    reply_json(405, #{error => <<"method_not_allowed">>}, Req0).

handle_post(Action, Req0) when Action =:= deposit; Action =:= withdraw ->
    AccountId = cowboy_req:binding(id, Req0),
    case read_amount(Req0) of
        {ok, Amount, Req1} ->
            Command = es_contract_command:new(Action, 1, #{amount => Amount}),
            Envelope = es_contract_command_envelope:new({bank_account, AccountId}, Command),
            {Status, Body} = dispatch_response(es_kernel:dispatch(Envelope)),
            reply_json(Status, Body, Req1);
        {error, Req1} ->
            reply_json(400, #{error => <<"invalid_request">>}, Req1)
    end;
handle_post(_, Req0) ->
    reply_json(405, #{error => <<"method_not_allowed">>}, Req0).

read_amount(Req0) ->
    case cowboy_req:read_body(Req0) of
        {ok, Body, Req1} ->
            try json:decode(Body) of
                #{<<"amount">> := Amount} when is_integer(Amount) ->
                    {ok, Amount, Req1};
                _ ->
                    {error, Req1}
            catch
                _:_ ->
                    {error, Req1}
            end;
        {more, _Body, Req1} ->
            {error, Req1}
    end.

-spec dispatch_response(es_contract_command_outcome:t()) -> {pos_integer(), map()}.
dispatch_response({committed, Revision}) ->
    {200, #{ok => true, outcome => <<"committed">>, revision => Revision}};
dispatch_response(Outcome) when Outcome =:= already_committed; Outcome =:= accepted_noop ->
    {200, #{ok => true, outcome => atom_to_binary(Outcome)}};
dispatch_response({rejected, insufficient_funds}) ->
    {422, #{error => <<"insufficient_funds">>}};
dispatch_response({rejected, invalid_command}) ->
    {400, #{error => <<"invalid_command">>}};
dispatch_response({rejected, _Reason}) ->
    {422, #{error => <<"command_rejected">>}};
dispatch_response({failed, {Conflict, Expected, Actual}}) when
    Conflict =:= wrong_expected_revision; Conflict =:= precondition_failed
->
    {409, #{error => atom_to_binary(Conflict), expected => Expected, actual => Actual}};
dispatch_response({failed, _Reason}) ->
    {500, #{error => <<"internal_error">>}};
dispatch_response({unknown, _Uncertainty}) ->
    {503, #{error => <<"outcome_unknown">>}}.

reply_options(Req0) ->
    cowboy_req:reply(204, cors_headers(), Req0).

reply_json(Status, Body, Req0) ->
    Headers0 = cors_headers(),
    Headers = Headers0#{<<"content-type">> => <<"application/json">>},
    cowboy_req:reply(Status, Headers, json:encode(Body), Req0).

projection_position(undefined) ->
    null;
projection_position(Position) ->
    Position.

cors_headers() ->
    #{
        <<"access-control-allow-origin">> => <<"*">>,
        <<"access-control-allow-headers">> => <<"content-type">>,
        <<"access-control-allow-methods">> => <<"GET, POST, OPTIONS">>
    }.

port() ->
    case os:getenv("PORT") of
        false ->
            application:get_env(es_xp, http_port, 8080);
        Value ->
            parse_port(Value)
    end.

parse_port(Value) ->
    case string:to_integer(Value) of
        {Port, []} when Port >= 0, Port =< 65535 ->
            Port;
        _ ->
            error({invalid_http_port, Value})
    end.
