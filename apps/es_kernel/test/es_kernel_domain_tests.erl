-module(es_kernel_domain_tests).
-behaviour(es_contract_aggregate).
-export([init/0, handle_command/2, apply_event/2, handle_event/3]).

-include_lib("eunit/include/eunit.hrl").

-define(TYPE, es_kernel_custom_runtime_test).
-define(STORE, es_kernel_fixture:store()).

custom_runtime_aggregate_test() ->
    ok = es_kernel_registry:register(?TYPE, #{domain => domain()}),
    with_store(fun() ->
        replay_without_snapshot(),
        replay_without_version_callback(),
        retry_without_events()
    end).

replay_without_snapshot() ->
    Id = <<"replay">>,
    Stream = {?TYPE, Id},
    with_aggregate(Id, #{}, fun() ->
        Metadata = #{command_id => <<0:128>>, timestamp => <<"caller">>, tags => [audit]},
        #{headers := #{id := CommandId}} =
            Command = es_contract_command_envelope:new(
                Stream,
                es_contract_command:new(credit_pair, 1, {1, 1}),
                #{expected_revision => 0, metadata => Metadata}
            ),
        ?assertEqual({committed, 2}, es_kernel:dispatch(Command)),
        ?assertEqual(already_committed, es_kernel:dispatch(Command)),
        ?assertEqual(
            {rejected, insufficient_balance}, es_kernel:dispatch(envelope(Id, withdraw, 17))
        ),
        ?assertEqual(accepted_noop, es_kernel:dispatch(envelope(Id, idle, undefined))),
        [First, Second] = events(Stream),
        ?assertEqual([1, 2], [Seq || #{headers := #{sequence := Seq}} <- [First, Second]]),
        lists:foreach(
            fun(Event) ->
                ?assertMatch(
                    #{
                        headers := #{command_id := CommandId},
                        data := #{
                            type := <<"balance_changed">>,
                            schema_version := 1,
                            payload := {credit, 3}
                        }
                    },
                    Event
                ),
                ?assertEqual(Metadata, maps:get(metadata, Event))
            end,
            [First, Second]
        ),
        ?assertEqual(not_found, es_kernel_store:load_snapshot(?STORE, Stream, 2))
    end),
    with_aggregate(Id, #{}, fun() ->
        ?assertEqual({committed, 3}, es_kernel:dispatch(envelope(Id, withdraw, 16))),
        ?assertEqual(
            {rejected, insufficient_balance}, es_kernel:dispatch(envelope(Id, withdraw, 1))
        ),
        ?assertMatch(
            [
                #{headers := #{sequence := 1}, data := #{payload := {credit, 3}}},
                #{headers := #{sequence := 2}, data := #{payload := {credit, 3}}},
                #{headers := #{sequence := 3}, data := #{payload := {debit, 16}}}
            ],
            events(Stream)
        )
    end).

%% The test runtime declares no snapshot version, so nothing is ever saved.
replay_without_version_callback() ->
    Id = <<"unversioned">>,
    Stream = {?TYPE, Id},
    with_aggregate(Id, #{snapshot_interval => 2}, fun() ->
        ?assertEqual({committed, 1}, es_kernel:dispatch(envelope(Id, credit, 2))),
        ?assertEqual({committed, 2}, es_kernel:dispatch(envelope(Id, credit, 3))),
        ?assertEqual({committed, 3}, es_kernel:dispatch(envelope(Id, credit, 1))),
        ?assertEqual(not_found, es_kernel_store:load_snapshot(?STORE, Stream, 3)),
        ok = es_kernel_store:store_snapshot(?STORE, es_contract_snapshot:new(Stream, 3, 1, 0, 0))
    end),
    with_aggregate(Id, #{}, fun() ->
        ?assertEqual({committed, 4}, es_kernel:dispatch(envelope(Id, withdraw, 28))),
        ?assertEqual(
            {rejected, insufficient_balance}, es_kernel:dispatch(envelope(Id, withdraw, 1))
        ),
        ?assertMatch(
            [#{headers := #{sequence := 4}, data := #{payload := {debit, 28}}}],
            lists:nthtail(3, events(Stream))
        )
    end).

retry_without_events() ->
    Id = <<"no-event-retry">>,
    Check = envelope(Id, check_balance, 10),
    Debit = envelope(Id, withdraw, 12),
    with_aggregate(Id, #{}, fun() ->
        ?assertEqual(accepted_noop, es_kernel:dispatch(Check)),
        ?assertEqual({rejected, insufficient_balance}, es_kernel:dispatch(Debit)),
        {committed, 1} = es_kernel:dispatch(envelope(Id, credit, 2)),
        ?assertEqual({rejected, balance_mismatch}, es_kernel:dispatch(Check)),
        ?assertEqual({committed, 2}, es_kernel:dispatch(Debit))
    end),
    ?assertMatch(
        [#{data := #{payload := {credit, 6}}}, #{data := #{payload := {debit, 12}}}],
        events({?TYPE, Id})
    ).

%% The aggregate decides on the sum; the projection independently records each fact.
init() -> 0.

handle_command(#{type := check, payload := Total}, Total) -> {accepted, []};
handle_command(#{type := check}, _) -> {rejected, wrong_total};
handle_command(#{type := emit, payload := Events}, _) -> {accepted, Events};
handle_command(#{type := crash}, _) -> error(badarith).

apply_event(#{type := credited, schema_version := 3, payload := #{amount := N}}, Total) ->
    Total + N.

handle_event(
    #{data := #{type := credited, schema_version := 3, payload := #{amount := N}}} = E,
    Position,
    Total
) ->
    #{headers := #{sequence := Seq, recorded_at := 123}, metadata := #{source := archive}} = E,
    Seq = Position + 1,
    {ok, Total + N}.

history_test() ->
    Type = evolving_credits,
    Domain = #{runtime => erlang, module => ?MODULE},
    ok = es_kernel_registry:register(Type, #{
        domain => Domain, event_schema => es_kernel_event_schema_tests
    }),
    with_store(fun() ->
        Id = make_ref(),
        Stream = {Type, Id},
        Cmd = es_contract_command_envelope:new(
            Stream,
            es_contract_command:new(import, 1, []),
            #{metadata => #{source => archive}}
        ),
        History = [
            es_contract_event_envelope:new(Cmd, V, 123, es_contract_event:new(credited, V, N))
         || {V, N} <- [{1, 5}, {2, {credit, 7}}, {3, #{amount => 11}}]
        ],
        ?assertEqual({ok, 3}, es_kernel_store:append(?STORE, Stream, 0, History)),
        {ok, Total, 2} = es_projection:run_once(?STORE, ?MODULE, #{}),
        ?assertEqual(23, Total),
        {ok, Pid} = es_kernel_fixture:worker(Stream, #{}),
        Envelope = fun(Op, Data) ->
            es_contract_command_envelope:new(Stream, es_contract_command:new(Op, 1, Data))
        end,
        try
            ?assertEqual(accepted_noop, es_kernel:dispatch(Envelope(check, Total))),
            Current = es_contract_event:new(credited, 3, #{amount => 1}),
            lists:foreach(
                fun({Bad, Reason}) ->
                    ?assertEqual(
                        {failed, {event_validation_failed, 2, Reason}},
                        es_kernel:dispatch(Envelope(emit, [Current, Bad, Current]))
                    ),
                    ?assertEqual(accepted_noop, es_kernel:dispatch(Envelope(check, Total))),
                    ?assertEqual(History, events(Stream))
                end,
                [
                    {maps:remove(schema_version, Current), invalid_event},
                    {Current#{type := unknown}, {unknown_event_type, unknown}},
                    {Current#{schema_version := 1}, {unexpected_schema_version, {credited, 1}, 3}},
                    {Current#{schema_version := 4}, {unexpected_schema_version, {credited, 4}, 3}}
                ]
            ),
            Monitor = monitor(process, Pid),
            ?assertMatch(
                {unknown, {transmission, {worker_down, {badarith, _}}}},
                es_kernel:dispatch(Envelope(crash, undefined))
            ),
            ?assertMatch({badarith, _}, down(Monitor)),
            ?assertEqual(History, events(Stream))
        after
            case is_process_alive(Pid) of
                true -> gen_server:stop(Pid);
                false -> ok
            end
        end,
        Broken = es_contract_event_envelope:new(
            es_contract_command_envelope:new(Stream, es_contract_command:new(import, 1, [])),
            4,
            123,
            es_contract_event:new(credited, 1, invalid)
        ),
        {ok, 4} = es_kernel_store:append(?STORE, Stream, 3, [Broken]),
        Failure = {upcast_failed, {credited, 2}, bad_amount},
        ?assertMatch(
            {error, {rehydration_failed, {normalization_failed, 4, Failure}}},
            es_kernel_fixture:worker(Stream, #{})
        ),
        ?assertEqual(
            {error, {normalization_failed, Stream, 4, 3, Failure}},
            es_projection:run_once(?STORE, ?MODULE, #{})
        ),
        ?assertEqual(History ++ [Broken], events(Stream))
    end).

failure_lifecycle_test() ->
    ok = es_kernel_registry:register(?TYPE, #{domain => domain()}),
    ok = es_kernel_registry:register(init_failure, #{domain => (domain())#{fail => init}}),
    ok = es_kernel_registry:register(apply_failure, #{domain => (domain())#{fail => apply}}),
    with_store(fun() ->
        Id = make_ref(),
        ?assertEqual(
            {error, {rehydration_failed, {initialization_failed, timeout}}},
            es_kernel_fixture:worker({init_failure, Id}, #{})
        ),
        {ok, Pid} = es_kernel_fixture:worker({?TYPE, Id}, #{}),
        Ref = monitor(process, Pid),
        ?assertEqual(
            {failed, {execution_failed, {execution_failed, trap}}},
            es_kernel:dispatch(envelope(Id, fail, undefined))
        ),
        ?assertEqual(normal, down(Ref)),
        ?assertEqual([], events({?TYPE, Id})),
        Stream = {apply_failure, Id},
        Cmd = es_contract_command_envelope:new(Stream, es_contract_command:new(credit, 1, 2)),
        {ok, Writer} = es_kernel_fixture:worker(Stream, #{}),
        Monitor = monitor(process, Writer),
        ?assertEqual({committed, 1}, es_kernel:dispatch(Cmd)),
        ?assertEqual({evolution_failed, 1, timeout}, down(Monitor)),
        ?assertEqual(
            {error, {rehydration_failed, {evolution_failed, 1, timeout}}},
            es_kernel_fixture:worker(Stream, #{})
        ),
        ?assertMatch([#{data := #{payload := {credit, 6}}}], events(Stream))
    end).

down(Ref) ->
    receive
        {'DOWN', Ref, process, _, Reason} -> Reason
    after 1000 -> error(worker_still_alive)
    end.

domain() ->
    #{runtime => es_kernel_test_runtime, initial => 10, step => 3}.

envelope(Id, Type, Payload) ->
    es_contract_command_envelope:new({?TYPE, Id}, es_contract_command:new(Type, 1, Payload)).

events(Stream) ->
    {ok, Head} = es_kernel_store:head(?STORE, Stream),
    {ok, Events} = es_kernel_store:read_stream(?STORE, Stream, {1, infinity}, Head + 1),
    Events.

with_aggregate(Id, Options, Fun) ->
    {ok, Pid} = es_kernel_fixture:worker({?TYPE, Id}, Options#{inactivity_timeout => 60000}),
    try
        Fun()
    after
        gen_server:stop(Pid)
    end.

with_store(Fun) ->
    Settings = [
        {event_table_name, es_kernel_runtime_test_events},
        {snapshot_table_name, es_kernel_runtime_test_snapshots}
    ],
    Previous = [{Key, application:get_env(es_store_ets, Key)} || {Key, _} <- Settings],
    lists:foreach(
        fun({Key, Value}) -> application:set_env(es_store_ets, Key, Value) end, Settings
    ),
    try
        ok = es_store_ets:start(),
        Cleanup = es_kernel_fixture:start(es_kernel_store:new(es_store_ets, es_store_ets), #{}),
        try
            Fun()
        after
            ok = es_kernel_fixture:stop(Cleanup)
        end
    after
        es_store_ets:stop(),
        lists:foreach(
            fun
                ({Key, {ok, Value}}) -> application:set_env(es_store_ets, Key, Value);
                ({Key, undefined}) -> application:unset_env(es_store_ets, Key)
            end,
            Previous
        )
    end.
