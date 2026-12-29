-module(es_kernel_test_runtime).
-behaviour(es_contract_domain).

-export([init/1, handle_command/3, apply_event/3]).

init(#{fail := init}) -> {error, timeout};
init(#{initial := Initial}) -> {ok, #{balance => Initial}}.

handle_command(#{step := Step}, #{schema_version := 1, type := credit, payload := Units}, _) ->
    accept([{credit, Units * Step}]);
handle_command(
    #{step := Step}, #{schema_version := 1, type := credit_pair, payload := {First, Second}}, _
) ->
    accept([{credit, First * Step}, {credit, Second * Step}]);
handle_command(_, #{schema_version := 1, type := withdraw, payload := Amount}, #{balance := Balance}) when
    Amount > Balance
->
    {ok, {rejected, insufficient_balance}};
handle_command(_, #{schema_version := 1, type := withdraw, payload := Amount}, _) ->
    accept([{debit, Amount}]);
handle_command(_, #{schema_version := 1, type := check_balance, payload := Balance}, #{
    balance := Balance
}) ->
    {ok, {accepted, []}};
handle_command(_, #{schema_version := 1, type := check_balance}, _) ->
    {ok, {rejected, balance_mismatch}};
handle_command(_, #{schema_version := 1, type := idle}, _) ->
    {ok, {accepted, []}};
handle_command(_, #{type := fail}, _) ->
    {error, {execution_failed, trap}}.

accept(Changes) ->
    {ok,
        {accepted, [es_contract_event:new(<<"balance_changed">>, 1, Change) || Change <- Changes]}}.

apply_event(#{fail := apply}, _, _) ->
    {error, timeout};
apply_event(
    _, #{type := <<"balance_changed">>, schema_version := 1, payload := {credit, Amount}}, #{
        balance := Balance
    }
) ->
    {ok, #{balance => Balance + Amount}};
apply_event(
    _, #{type := <<"balance_changed">>, schema_version := 1, payload := {debit, Amount}}, #{
        balance := Balance
    }
) ->
    {ok, #{balance => Balance - Amount}}.
