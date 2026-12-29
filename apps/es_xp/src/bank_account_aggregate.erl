-module(bank_account_aggregate).

-behaviour(es_contract_aggregate).

%% Callbacks implementation

-export([init/0, event_type/1, handle_command/2, apply_event/2]).

init() ->
    #{balance => 0}.

event_type(#{type := Type}) ->
    Type.

handle_command(#{type := Type, schema_version := 1, payload := #{amount := Amount}}, State) when
    Amount > 0
->
    decide(Type, Amount, State);
handle_command(_, _) ->
    {error, invalid_command}.

decide(deposit, Amount, _) ->
    {ok, [#{type => deposited, amount => Amount}]};
decide(withdraw, Amount, #{balance := Balance}) when Amount =< Balance ->
    {ok, [#{type => withdrawn, amount => Amount}]};
decide(withdraw, _, _) ->
    {error, insufficient_funds};
decide(_, _, _) ->
    {error, invalid_command}.

apply_event(#{type := deposited, amount := Amount}, #{balance := Bal}) ->
    #{balance => Bal + Amount};
apply_event(#{type := withdrawn, amount := Amount}, #{balance := Bal}) ->
    #{balance => Bal - Amount}.
