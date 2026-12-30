-module(es_kernel_snapshot_tests).
-behaviour(es_contract_aggregate).

-include_lib("eunit/include/eunit.hrl").

-export([init/0, handle_command/2, apply_event/2, snapshot_version/0]).
%% Also acts as an unavailable snapshot store.
-export([store/1, load_latest/2]).

-define(TYPE, es_kernel_snapshot_test).
-define(VERSION, {?MODULE, version}).

init() -> 0.

handle_command(#{type := add, payload := N}, _) ->
    {accepted, [es_contract_event:new(added, 1, N)]};
handle_command(#{type := check, payload := Total}, Total) ->
    {accepted, []};
handle_command(#{type := check}, _) ->
    {rejected, wrong_total}.

apply_event(#{type := added, payload := N}, Total) ->
    Total + N.

snapshot_version() ->
    (persistent_term:get(?VERSION))().

store(_) ->
    {error, {storage_failure, unavailable}}.

load_latest(_, _) ->
    {error, {storage_failure, unavailable}}.

snapshot_test_() ->
    [
        {setup, fun() -> setup(Store) end, fun teardown/1, {Name, Test}}
     || {Name, Store, Test} <- [
            {"no snapshot store", es_kernel_store:new(es_store_ets), fun without_store/0},
            {"mixed backends", es_kernel_store:new(es_store_ets, es_kernel_store_snapshot_stub),
                fun mixed_backends/0},
            {"unusable version keeps the commit", es_kernel_store:new(es_store_ets, es_store_ets),
                fun unusable_version/0},
            {"failed reads and writes leave replay intact",
                es_kernel_store:new(es_store_ets, ?MODULE), fun failing_store/0}
        ]
    ].

setup(Store) ->
    ok = es_kernel_registry:register(?TYPE, #{
        domain => #{runtime => erlang, module => ?MODULE}
    }),
    ok = es_store_ets:start(),
    ok = es_kernel_store_snapshot_stub:start(),
    es_kernel_fixture:start(Store, #{}).

teardown(Cleanup) ->
    ok = es_kernel_fixture:stop(Cleanup),
    _ = persistent_term:erase(?VERSION),
    ok = es_kernel_store_snapshot_stub:stop(),
    ok = es_store_ets:stop().

%% The version callback would crash the worker if it were called.
without_store() ->
    version(fun() -> error(version_requested) end),
    ?assertNot(es_kernel_store:has_snapshot_store(es_kernel_fixture:store())),
    add_and_recover().

mixed_backends() ->
    version(fun() -> 3 end),
    Stream = add_and_recover(),
    ?assertMatch(
        {ok, #{headers := #{revision := 2, snapshot_version := 3}, data := 12}},
        es_kernel_store_snapshot_stub:load_latest(Stream, 2)
    ),
    ?assertEqual(not_found, es_store_ets:load_latest(Stream, 2)).

unusable_version() ->
    lists:foreach(
        fun(Version) ->
            version(fun() -> Version end),
            Stream = add_and_recover(),
            ?assertEqual(not_found, es_store_ets:load_latest(Stream, 2))
        end,
        [0, not_a_version]
    ).

failing_store() ->
    version(fun() -> 1 end),
    add_and_recover().

version(Fun) ->
    persistent_term:put(?VERSION, Fun).

%% Commit two events with a snapshot after each, then recover in a new worker.
add_and_recover() ->
    Id = erlang:unique_integer([positive]),
    Stream = {?TYPE, Id},
    Send = fun(Pid, Type, Payload) ->
        es_kernel_aggregate:execute(
            Pid,
            es_contract_command_envelope:new(Stream, es_contract_command:new(Type, 1, Payload))
        )
    end,
    {ok, Writer} = es_kernel_fixture:worker(Stream, #{snapshot_interval => 1}),
    ?assertEqual({committed, 1}, Send(Writer, add, 5)),
    ?assertEqual({committed, 2}, Send(Writer, add, 7)),
    ?assertEqual(accepted_noop, Send(Writer, check, 12)),
    ok = gen_server:stop(Writer),
    {ok, Reader} = es_kernel_fixture:worker(Stream, #{}),
    ?assertEqual(accepted_noop, Send(Reader, check, 12)),
    ok = gen_server:stop(Reader),
    Stream.
