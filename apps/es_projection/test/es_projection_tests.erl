-module(es_projection_tests).

-include_lib("eunit/include/eunit.hrl").

-export([global_head/0, read_all/2, init/0, name/0, handle_event/3]).
-export([load_checkpoint/1, store_checkpoint/2]).

-define(STORE, es_kernel_store:new(es_store_ets)).
-define(STREAM_A, {projection_user, <<"account-A">>}).
-define(STREAM_B, {projection_order, <<"order-B">>}).

suite_test_() ->
    Tests = [
        {"run_once_processes_global_log", fun run_once_processes_global_log/0},
        {"run_once_stops_at_captured_head", fun run_once_stops_at_captured_head/0},
        {"run_once_reports_journal_failures", fun run_once_reports_journal_failures/0},
        {"run_once_ignores_checkpoints", fun run_once_ignores_checkpoints/0},
        {"run_once_respects_start_position", fun run_once_respects_start_position/0},
        {"run_once_does_not_checkpoint_filtered_events",
            fun run_once_does_not_checkpoint_filtered_events/0},
        {"normalize_only_selected_events", fun normalize_only_selected_events/0},
        {"failed_upcast_stops_delivery", fun failed_upcast_stops_delivery/0},
        {"crash before checkpoint replays the applied event", fun crash_before_checkpoint/0},
        {"disordered signals converge to polling alone", fun disordered_signals/0},
        {"continuous_runner_requires_checkpoint_store",
            fun continuous_runner_requires_checkpoint_store/0},
        {"continuous_runner_rejects_invalid_checkpoint_store",
            fun continuous_runner_rejects_invalid_checkpoint_store/0},
        {"continuous_runner_stops_on_checkpoint_store_start_failure",
            fun continuous_runner_stops_on_checkpoint_store_start_failure/0},
        {"continuous_runner_stops_on_checkpoint_store_load_failure",
            fun continuous_runner_stops_on_checkpoint_store_load_failure/0},
        {"continuous_runner_stops_on_unknown_checkpoint_store",
            fun continuous_runner_stops_on_unknown_checkpoint_store/0},
        {"continuous_runner_uses_application_checkpoint_store",
            fun continuous_runner_uses_application_checkpoint_store/0},
        {"continuous_filtered_events_are_checkpointed",
            fun continuous_filtered_events_are_checkpointed/0},
        {"continuous_failure_does_not_advance_checkpoint",
            fun continuous_failure_does_not_advance_checkpoint/0},
        {"empty_tick_preserves_start_position", fun empty_tick_preserves_start_position/0},
        {"ets_checkpoint_owner_outlives_direct_runner",
            fun ets_checkpoint_owner_outlives_direct_runner/0},
        {"ets_checkpoint_owner_handles_control_messages",
            fun ets_checkpoint_owner_handles_control_messages/0},
        {"ets_checkpoint_start_link_adopts_existing_owner",
            fun ets_checkpoint_start_link_adopts_existing_owner/0},
        {"ets_checkpoint_stop_is_idempotent", fun ets_checkpoint_stop_is_idempotent/0},
        {"ets_checkpoint_start_reports_invalid_table_configuration",
            fun ets_checkpoint_start_reports_invalid_table_configuration/0},
        {"journal loss stops a live consumer", fun journal_loss/0},
        {"polling_processes_later_events", fun polling_processes_later_events/0},
        {"projection recovers from failed subscription", fun failed_subscription/0},
        {"checkpoint_table_uses_projection_application_env",
            fun checkpoint_table_uses_projection_application_env/0},
        {"named_runner_can_be_stopped_by_name", fun named_runner_can_be_stopped_by_name/0}
    ],
    {foreach, fun setup/0, fun teardown/1, Tests}.

setup() ->
    ok = application:unset_env(es_projection, checkpoint_store),
    ok = es_kernel_registry:register(projection_user, #{event_schema => es_projection_fixture}),
    ok = es_kernel_registry:register(projection_order, #{}),
    es_store_ets:start(),
    es_projection_checkpoint_ets:start(),
    ok.

teardown(_) ->
    es_store_ets:stop(),
    es_projection_checkpoint_ets:stop(),
    ok.

journal_loss() ->
    append_sample_events(),
    {ok, Pid} = es_projection:start_link(
        ?STORE, es_projection_collect, #{
            checkpoint_store => es_projection_checkpoint_ets, poll_interval => 60000
        }
    ),
    {error, unknown_call} = gen_server:call(Pid, barrier),
    ?assertEqual({ok, 2}, es_projection_checkpoint_ets:load_checkpoint(collect_projection)),
    Ref = monitor(process, Pid),
    exit(whereis(es_store_ets_sup), kill),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    end,
    ?assertError(journal_lost, es_store_ets:start()).

run_once_processes_global_log() ->
    [EventA1, EventB1, EventA2] = append_sample_events(),

    ?assertMatch(
        {ok, [{created, 0}, {ordered, 1}, {updated, 2}], 2},
        es_projection:run_once(?STORE, es_projection_collect, #{})
    ),
    ?assertEqual(
        {error, not_found},
        es_projection_checkpoint_ets:load_checkpoint(collect_projection)
    ),
    ?assertNot(maps:is_key(position, EventA1)),
    ?assertNot(maps:is_key(position, EventB1)),
    ?assertNot(maps:is_key(position, EventA2)).

run_once_stops_at_captured_head() ->
    First = es_projection_fixture:event(?STREAM_A, 1, created),
    Second = es_projection_fixture:event(?STREAM_A, 2, updated),
    ?assertEqual(
        {ok, [], undefined},
        run_after_head(fun() -> {ok, 1} = es_store_ets:append(?STREAM_A, 0, [First]) end)
    ),
    ?assertEqual(
        {ok, [{created, 0}], 0},
        run_after_head(fun() -> {ok, 2} = es_store_ets:append(?STREAM_A, 1, [Second]) end)
    ),
    ?assertEqual(
        {ok, [{created, 0}, {updated, 1}], 1},
        es_projection:run_once(?STORE, es_projection_collect, #{})
    ).

run_once_reports_journal_failures() ->
    append_sample_events(),
    ?assertMatch(
        {error, {read_failed, {storage_failure, _}}},
        run_after_head(fun es_store_ets:stop/0)
    ),
    ?assertMatch(
        {error, {head_failed, {storage_failure, _}}},
        es_projection:run_once(?STORE, es_projection_collect, #{})
    ).

%% Interleave a publication or journal loss between head capture and the first page.
run_after_head(Action) ->
    put({?MODULE, after_head}, Action),
    try
        es_projection:run_once(es_kernel_store:new(?MODULE), es_projection_collect, #{})
    after
        erase({?MODULE, after_head})
    end.

global_head() ->
    Head = es_store_ets:global_head(),
    case get({?MODULE, after_head}) of
        undefined -> ok;
        Action -> Action()
    end,
    Head.

read_all(Range, Limit) ->
    es_store_ets:read_all(Range, Limit).

run_once_ignores_checkpoints() ->
    append_sample_events(),
    ok = es_projection_checkpoint_ets:store_checkpoint(collect_projection, 0),

    ?assertMatch(
        {ok, [{created, 0}, {ordered, 1}, {updated, 2}], 2},
        es_projection:run_once(?STORE, es_projection_collect, #{})
    ),
    ?assertEqual(
        {ok, 0},
        es_projection_checkpoint_ets:load_checkpoint(collect_projection)
    ).

run_once_respects_start_position() ->
    append_sample_events(),

    ?assertMatch(
        {ok, [{ordered, 1}, {updated, 2}], 2},
        es_projection:run_once(
            ?STORE, es_projection_collect, #{start_position => 1}
        )
    ),
    ?assertEqual(
        {error, not_found},
        es_projection_checkpoint_ets:load_checkpoint(collect_projection)
    ).

run_once_does_not_checkpoint_filtered_events() ->
    append_sample_events(),

    ?assertMatch(
        {ok, [{created, 0}, {updated, 2}], 2},
        es_projection:run_once(?STORE, es_projection_filtered, #{})
    ),
    ?assertEqual(
        {error, not_found},
        es_projection_checkpoint_ets:load_checkpoint(filtered_projection)
    ).

normalize_only_selected_events() ->
    Stream = {unregistered_projection_type, <<"ignored">>},
    Skipped = es_projection_fixture:event(Stream, 1, ignored),
    Historical = renamed(1, <<"Ada">>),
    Current = Historical#{data := es_contract_event:new(renamed, 3, #{name => <<"Ada">>})},
    {ok, 1} = es_kernel_store:append(?STORE, Stream, 0, [Skipped]),
    {ok, 1} = es_kernel_store:append(?STORE, ?STREAM_A, 0, [Historical]),
    ?assertEqual(
        {error, {normalization_failed, Stream, 1, 0, {unknown_aggregate_type, element(1, Stream)}}},
        es_projection:run_once(?STORE, es_projection_collect, #{})
    ),
    ?assertEqual({ok, [], 1}, es_projection:run_once(?STORE, es_projection_filtered, #{})),
    ?assertEqual({Current, 1}, delivery()),
    ?assertEqual(
        {error, not_found}, es_projection_checkpoint_ets:load_checkpoint(filtered_projection)
    ),

    {ok, Pid} = es_projection:start_link(
        ?STORE, es_projection_filtered, #{checkpoint_store => es_projection_checkpoint_ets}
    ),
    try
        ?assertEqual({Current, 1}, delivery())
    after
        es_projection:stop(Pid)
    end,
    ?assertEqual({ok, 1}, es_projection_checkpoint_ets:load_checkpoint(filtered_projection)),
    assert_no_delivery().

failed_upcast_stops_delivery() ->
    First = renamed(1, <<"Ada">>),
    Bad = renamed(2, <<>>),
    Later = renamed(3, <<"Grace">>),
    {ok, 3} = append_batch(0, [First, Bad, Later]),
    Failure = {normalization_failed, ?STREAM_A, 2, 1, {upcast_failed, {renamed, 2}, empty_name}},
    ?assertEqual({error, Failure}, es_projection:run_once(?STORE, es_projection_filtered, #{})),
    ?assertMatch({#{data := #{schema_version := 3}}, 0}, delivery()),
    assert_no_delivery(),
    ?assertEqual(
        {error, not_found}, es_projection_checkpoint_ets:load_checkpoint(filtered_projection)
    ),

    ?assertEqual(Failure, runner_failure(es_projection_filtered)),
    ?assertMatch({#{data := #{schema_version := 3}}, 0}, delivery()),
    assert_no_delivery(),
    ?assertEqual({ok, 0}, es_projection_checkpoint_ets:load_checkpoint(filtered_projection)),
    ?assertEqual(Failure, runner_failure(es_projection_filtered)),
    assert_no_delivery(),
    ?assertEqual({ok, 0}, es_projection_checkpoint_ets:load_checkpoint(filtered_projection)).

crash_before_checkpoint() ->
    Events = [renamed(1, <<"Ada">>), renamed(2, <<"Grace">>), renamed(3, <<"Mary">>)],
    {ok, 3} = append_batch(0, Events),
    ?assertEqual(before_checkpoint, runner_failure(es_projection_filtered, ?MODULE)),
    ?assertMatch({_, 0}, delivery()),
    Applied = {_, 1} = delivery(),
    assert_no_delivery(),
    ?assertEqual({ok, 0}, es_projection_checkpoint_ets:load_checkpoint(filtered_projection)),
    {ok, Pid} = es_projection:start_link(
        ?STORE, es_projection_filtered, #{checkpoint_store => es_projection_checkpoint_ets}
    ),
    try
        ?assertEqual(Applied, delivery()),
        ?assertMatch({_, 2}, delivery()),
        assert_checkpoint(Pid, filtered_projection, 2),
        assert_no_delivery()
    after
        es_projection:stop(Pid)
    end.

%% Crash inside the checkpoint backend, after the handler has returned.
load_checkpoint(Name) ->
    es_projection_checkpoint_ets:load_checkpoint(Name).

store_checkpoint(filtered_projection, 1) ->
    exit(before_checkpoint);
store_checkpoint(Name, Position) ->
    es_projection_checkpoint_ets:store_checkpoint(Name, Position).

%% Capture the actual callback state at every delivery, independently of the checkpoint.
init() -> [].

name() -> observed_projection.

handle_event(
    #{metadata := #{observer := Observer}, data := #{payload := #{name := Name}}},
    Position,
    State
) ->
    View = [{Position, Name} | State],
    Observer ! {applied, self(), View},
    {ok, View}.

disordered_signals() ->
    {ok, Service} = es_kernel_notification:start_link(),
    WithSignals =
        try
            %% Intercept the writer's hints. The runner reads the same journal
            %% through this module so it receives only the hints we forward.
            {ok, Ref} = es_kernel_notification:subscribe(es_store_ets),
            Result = observe_view(fun(Pid) ->
                First = publish(1, <<"Ada">>),
                Second = publish(2, <<"Grace">>),
                Pid ! Second,
                Pid ! Second,
                Pid ! First,
                assert_checkpoint(Pid, observed_projection, 1),
                %% Drop the final signal. There are no further writes.
                events_available = publish(3, <<"Mary">>)
            end),
            demonitor(Ref, [flush]),
            Result
        after
            gen_server:stop(Service)
        end,
    ok = es_projection_checkpoint_ets:stop(),
    ok = es_projection_checkpoint_ets:start(),
    Polling = observe_view(fun(_Pid) -> ok end),
    ?assertEqual({[{2, <<"Mary">>}, {1, <<"Grace">>}, {0, <<"Ada">>}], {ok, 2}}, Polling),
    ?assertEqual(Polling, WithSignals).

publish(Sequence, Name) ->
    {ok, Sequence} = es_kernel_store:append(?STORE, ?STREAM_A, Sequence - 1, [
        renamed(Sequence, Name)
    ]),
    receive
        events_available -> events_available
    after 1000 ->
        error(missing_signal)
    end.

observe_view(Schedule) ->
    {ok, Pid} = es_projection:start_link(
        es_kernel_store:new(?MODULE),
        ?MODULE,
        #{checkpoint_store => es_projection_checkpoint_ets, poll_interval => 20}
    ),
    try
        {error, unknown_call} = gen_server:call(Pid, barrier),
        Schedule(Pid),
        [{0, _}] = applied(Pid),
        [{1, _} | _] = applied(Pid),
        View = [{2, _} | _] = applied(Pid),
        {error, unknown_call} = gen_server:call(Pid, barrier),
        receive
            {applied, Pid, Unexpected} -> error({extra_delivery, Unexpected})
        after 0 ->
            {View, es_projection_checkpoint_ets:load_checkpoint(observed_projection)}
        end
    after
        es_projection:stop(Pid)
    end.

applied(Pid) ->
    receive
        {applied, Pid, View} -> View
    after 1000 ->
        error(missing_view_update)
    end.

renamed(Sequence, Name) ->
    es_projection_fixture:envelope(
        ?STREAM_A, Sequence, es_contract_event:new(renamed, 1, Name), #{observer => self()}
    ).

delivery() ->
    receive
        {delivered, Envelope, Position} -> {Envelope, Position}
    after 1000 ->
        error(missing_delivery)
    end.

assert_no_delivery() ->
    receive
        {delivered, Envelope, Position} -> error({unexpected_delivery, Envelope, Position})
    after 0 ->
        ok
    end.

continuous_runner_requires_checkpoint_store() ->
    Parent = self(),
    _Owner = spawn(fun() ->
        process_flag(trap_exit, true),
        Parent ! {startup_result, es_projection:start_link(?STORE, es_projection_collect, #{})}
    end),
    receive
        {startup_result, Result} ->
            ?assertEqual({error, checkpoint_store_not_configured}, Result)
    after 1000 ->
        ?assert(false)
    end.

continuous_runner_rejects_invalid_checkpoint_store() ->
    ?assertEqual(
        {error, invalid_checkpoint_store},
        start_link_result(#{checkpoint_store => 1})
    ).

continuous_runner_stops_on_checkpoint_store_start_failure() ->
    ?assertEqual(
        {error, checkpoint_start_failed},
        start_link_result(#{checkpoint_store => es_projection_checkpoint_start_failing})
    ).

continuous_runner_stops_on_checkpoint_store_load_failure() ->
    ?assertEqual(
        {error, checkpoint_load_failed},
        start_link_result(#{checkpoint_store => es_projection_checkpoint_load_failing})
    ).

continuous_runner_stops_on_unknown_checkpoint_store() ->
    ?assertMatch(
        {error, _},
        start_link_result(#{checkpoint_store => unknown_projection_checkpoint_store})
    ).

continuous_runner_uses_application_checkpoint_store() ->
    ok = application:set_env(es_projection, checkpoint_store, es_projection_checkpoint_ets),
    Event = es_projection_fixture:event(?STREAM_A, 1, created),
    ?assertEqual({ok, 1}, es_kernel_store:append(?STORE, ?STREAM_A, 0, [Event])),
    {ok, Pid} = es_projection:start_link(
        ?STORE, es_projection_collect, #{poll_interval => 20}
    ),
    try
        assert_checkpoint(Pid, collect_projection, 0)
    after
        es_projection:stop(Pid),
        ok = application:unset_env(es_projection, checkpoint_store)
    end.

continuous_filtered_events_are_checkpointed() ->
    append_sample_events(),
    {ok, Pid} = es_projection:start_link(
        ?STORE,
        es_projection_filtered,
        #{checkpoint_store => es_projection_checkpoint_ets, poll_interval => 20}
    ),
    try
        assert_checkpoint(Pid, filtered_projection, 2)
    after
        es_projection:stop(Pid)
    end.

append_batch(Revision, [#{headers := #{command_id := Id}} | _] = Events) ->
    Batch = [E#{headers := H#{command_id := Id}} || #{headers := H} = E <- Events],
    es_kernel_store:append(?STORE, ?STREAM_A, Revision, Batch).

continuous_failure_does_not_advance_checkpoint() ->
    EventOk = es_projection_fixture:event(?STREAM_A, 1, created),
    EventFail = es_projection_fixture:event(?STREAM_A, 2, fail),
    ?assertEqual({ok, 2}, append_batch(0, [EventOk, EventFail])),
    ?assertEqual({handle_event_failed, 1, boom}, runner_failure(es_projection_failing)),
    ?assertEqual(
        {ok, 0},
        es_projection_checkpoint_ets:load_checkpoint(failing_projection)
    ).

runner_failure(Module) ->
    runner_failure(Module, es_projection_checkpoint_ets).

runner_failure(Module, CheckpointStore) ->
    Trapping = process_flag(trap_exit, true),
    try
        {ok, Pid} = es_projection:start_link(
            ?STORE, Module, #{checkpoint_store => CheckpointStore}
        ),
        receive
            {'EXIT', Pid, Reason} -> Reason
        after 1000 ->
            es_projection:stop(Pid),
            error(runner_did_not_stop)
        end
    after
        process_flag(trap_exit, Trapping)
    end.

empty_tick_preserves_start_position() ->
    InitialEvents = [
        es_projection_fixture:event(?STREAM_A, 1, created),
        es_projection_fixture:event(?STREAM_A, 2, fail)
    ],
    ?assertEqual({ok, 2}, append_batch(0, InitialEvents)),
    ok = es_projection_checkpoint_ets:store_checkpoint(failing_projection, 0),
    {ok, Pid} = es_projection:start_link(
        ?STORE,
        es_projection_failing,
        #{
            checkpoint_store => es_projection_checkpoint_ets,
            start_position => 10,
            poll_interval => 20
        }
    ),
    try
        {error, unknown_call} = gen_server:call(Pid, barrier),
        LaterEvents = [
            es_projection_fixture:event(?STREAM_A, Sequence, created)
         || Sequence <- lists:seq(3, 11)
        ],
        ?assertEqual({ok, 11}, append_batch(2, LaterEvents)),
        Pid ! events_available,
        assert_checkpoint(Pid, failing_projection, 10),
        ?assert(is_process_alive(Pid))
    after
        case is_process_alive(Pid) of
            true ->
                es_projection:stop(Pid);
            false ->
                ok
        end
    end.

ets_checkpoint_owner_outlives_direct_runner() ->
    ok = es_projection_checkpoint_ets:stop(),
    {ok, Pid} = es_projection:start_link(
        ?STORE, es_projection_collect, #{checkpoint_store => es_projection_checkpoint_ets}
    ),
    try
        Owner = ets:info(projection_checkpoints, owner),
        ?assertNotEqual(Pid, Owner),
        ?assertEqual(Owner, erlang:whereis(es_projection_checkpoint_ets))
    after
        es_projection:stop(Pid)
    end,
    ?assertNotEqual(undefined, ets:info(projection_checkpoints)).

ets_checkpoint_owner_handles_control_messages() ->
    Owner = erlang:whereis(es_projection_checkpoint_ets),
    ?assertEqual(ok, gen_server:call(Owner, unexpected_call)),
    gen_server:cast(Owner, unexpected_cast),
    Owner ! unexpected_info,
    ?assertEqual(ok, gen_server:call(Owner, unexpected_call_after_messages)),
    ?assertEqual(
        {ok, #{}},
        es_projection_checkpoint_ets:code_change(undefined, #{}, undefined)
    ).

ets_checkpoint_start_link_adopts_existing_owner() ->
    Owner = erlang:whereis(es_projection_checkpoint_ets),
    try
        ?assertEqual({ok, Owner}, es_projection_checkpoint_ets:start_link())
    after
        erlang:unlink(Owner)
    end.

ets_checkpoint_stop_is_idempotent() ->
    ok = es_projection_checkpoint_ets:stop(),
    ?assertEqual(ok, es_projection_checkpoint_ets:stop()),
    {ok, Owner} = es_projection_checkpoint_ets:start_link(),
    try
        ?assertEqual(Owner, erlang:whereis(es_projection_checkpoint_ets))
    after
        erlang:unlink(Owner)
    end.

ets_checkpoint_start_reports_invalid_table_configuration() ->
    ok = es_projection_checkpoint_ets:stop(),
    ok = application:set_env(es_projection, projection_checkpoint_table_name, []),
    try
        ?assertMatch({error, _}, es_projection_checkpoint_ets:start())
    after
        ok = application:unset_env(es_projection, projection_checkpoint_table_name),
        ok = es_projection_checkpoint_ets:start()
    end.

polling_processes_later_events() ->
    {ok, Service} = es_kernel_notification:start_link(),
    ok = sys:suspend(Service),
    try
        {ok, Pid} = es_projection:start_link(
            ?STORE,
            es_projection_filtered,
            #{checkpoint_store => es_projection_checkpoint_ets, poll_interval => 20}
        ),
        try
            {error, unknown_call} = gen_server:call(Pid, barrier),
            {ok, 1} = es_kernel_store:append(?STORE, ?STREAM_A, 0, [renamed(1, <<"Ada">>)]),
            ?assertMatch({_, 0}, delivery()),
            assert_checkpoint(Pid, filtered_projection, 0)
        after
            es_projection:stop(Pid)
        end
    after
        ok = sys:resume(Service),
        gen_server:stop(Service)
    end.

failed_subscription() ->
    {Failing, Ref} = spawn_monitor(fun() ->
        receive
            _ -> exit(unavailable)
        end
    end),
    true = register(es_kernel_notification, Failing),
    {ok, Pid} = es_projection:start_link(
        ?STORE,
        es_projection_collect,
        #{checkpoint_store => es_projection_checkpoint_ets, poll_interval => 60000}
    ),
    try
        receive
            {'DOWN', Ref, process, Failing, unavailable} -> ok
        after 1000 ->
            error(no_subscription_attempt)
        end,
        {ok, Service} = es_kernel_notification:start_link(),
        try
            es_projection_fixture:await_subscription(Pid),
            {error, unknown_call} = gen_server:call(Pid, barrier),
            Event = es_projection_fixture:event(?STREAM_A, 1, created),
            ?assertEqual({ok, 1}, es_kernel_store:append(?STORE, ?STREAM_A, 0, [Event])),
            _ = sys:get_state(Service),
            assert_checkpoint(Pid, collect_projection, 0)
        after
            gen_server:stop(Service)
        end
    after
        es_projection:stop(Pid),
        exit(Failing, kill)
    end.

named_runner_can_be_stopped_by_name() ->
    RunnerName = named_projection_runner,
    {ok, Pid} = es_projection:start_link(
        ?STORE,
        es_projection_collect,
        #{name => RunnerName, checkpoint_store => es_projection_checkpoint_ets, poll_interval => 20}
    ),
    try
        ?assertEqual(Pid, erlang:whereis(RunnerName)),
        ?assertEqual(ok, es_projection:stop(RunnerName)),
        ?assertEqual(undefined, erlang:whereis(RunnerName))
    after
        case erlang:whereis(RunnerName) of
            undefined ->
                ok;
            _ ->
                es_projection:stop(RunnerName)
        end
    end.

checkpoint_table_uses_projection_application_env() ->
    CustomTable = projection_checkpoints_test,
    ok = application:set_env(es_projection, projection_checkpoint_table_name, CustomTable),
    ok = es_projection_checkpoint_ets:start(),
    ?assertNotEqual(undefined, ets:info(CustomTable)),
    ok = es_projection_checkpoint_ets:stop(),
    ok = application:unset_env(es_projection, projection_checkpoint_table_name),
    ok = es_projection_checkpoint_ets:start().

append_sample_events() ->
    EventA1 = es_projection_fixture:event(?STREAM_A, 1, created),
    EventB1 = es_projection_fixture:event(?STREAM_B, 1, ordered),
    EventA2 = es_projection_fixture:event(?STREAM_A, 2, updated),
    ?assertEqual({ok, 1}, es_kernel_store:append(?STORE, ?STREAM_A, 0, [EventA1])),
    ?assertEqual({ok, 1}, es_kernel_store:append(?STORE, ?STREAM_B, 0, [EventB1])),
    ?assertEqual({ok, 2}, es_kernel_store:append(?STORE, ?STREAM_A, 1, [EventA2])),
    [EventA1, EventB1, EventA2].

assert_checkpoint(Pid, ProjectionName, Position) ->
    {error, unknown_call} = gen_server:call(Pid, barrier),
    ?assertEqual({ok, Position}, es_projection_checkpoint_ets:load_checkpoint(ProjectionName)).

start_link_result(Options) ->
    Parent = self(),
    _Owner = spawn(fun() ->
        process_flag(trap_exit, true),
        Parent ! {startup_result, es_projection:start_link(?STORE, es_projection_collect, Options)}
    end),
    receive
        {startup_result, Result} ->
            Result
    after 1000 ->
        ?assert(false)
    end.
