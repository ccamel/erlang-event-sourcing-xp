-module(bank_account_aggregate).

-behaviour(es_contract_aggregate).

%% Callbacks implementation

-export([init/0, handle_command/2, apply_event/2, snapshot_version/0]).

snapshot_version() ->
    1.

init() ->
    #{balance => 0}.

handle_command(#{type := Type, schema_version := 1, payload := #{amount := Amount}}, State) when
    Amount > 0
->
    decide(Type, Amount, State);
handle_command(_, _) ->
    {rejected, invalid_command}.

decide(deposit, Amount, _) ->
    {accepted, [es_contract_event:new(deposited, 1, #{amount => Amount})]};
decide(withdraw, Amount, #{balance := Balance}) when Amount =< Balance ->
    {accepted, [es_contract_event:new(withdrawn, 1, #{amount => Amount})]};
decide(withdraw, _, _) ->
    {rejected, insufficient_funds};
decide(_, _, _) ->
    {rejected, invalid_command}.

apply_event(#{type := deposited, schema_version := 1, payload := #{amount := Amount}}, #{
    balance := Bal
}) ->
    #{balance => Bal + Amount};
apply_event(#{type := withdrawn, schema_version := 1, payload := #{amount := Amount}}, #{
    balance := Bal
}) ->
    #{balance => Bal - Amount}.
