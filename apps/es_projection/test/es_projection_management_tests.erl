-module(es_projection_management_tests).

-include_lib("eunit/include/eunit.hrl").

-define(STORE, es_kernel_store:new(es_store_ets, es_store_ets)).
-define(STREAM_A, {?MODULE, <<"account-A">>}).

suite_test_() ->
    Tests = [
        {"managed_runner_can_be_started_and_stopped",
            fun managed_runner_can_be_started_and_stopped/0},
        {"managed_runner_wakes_on_append", fun managed_runner_wakes_on_append/0},
        {"managed_runner_recovers_after_scope_restart",
            fun managed_runner_recovers_after_scope_restart/0},
        {"notification scope is independent of the default scope", fun scope_isolation/0},
        {"managed_runner_start_is_idempotent", fun managed_runner_start_is_idempotent/0},
        {"managed_runner_ignores_stale_subscription_messages",
            fun managed_runner_ignores_stale_subscription_messages/0},
        {"dead_runner_is_removed_from_registry", fun dead_runner_is_removed_from_registry/0}
    ],
    {foreach, fun setup/0, fun teardown/1, Tests}.

setup() ->
    ok = es_kernel_registry:register(?MODULE, #{}),
    {ok, Started} = application:ensure_all_started([es_store_ets, es_kernel, es_projection]),
    Started.

teardown(Started) ->
    _ = es_projection:stop(collect_projection),
    _ = es_projection:stop(failing_projection),
    lists:foreach(fun application:stop/1, lists:reverse(Started)),
    ok.

managed_runner_can_be_started_and_stopped() ->
    ?assertEqual({error, not_found}, es_projection:lookup(collect_projection)),

    {ok, Pid} = es_projection:start(
        ?STORE, es_projection_collect, #{
            checkpoint_store => es_projection_checkpoint_ets, poll_interval => 20
        }
    ),
    ?assertEqual({ok, Pid}, es_projection:lookup(collect_projection)),

    ?assertEqual(ok, es_projection:stop(collect_projection)),
    ?assertEqual({error, not_found}, es_projection:lookup(collect_projection)).

managed_runner_wakes_on_append() ->
    FirstEvent = es_projection_fixture:event(?STREAM_A, 1, created),
    SecondEvent = es_projection_fixture:event(?STREAM_A, 2, updated),
    ?assertEqual({ok, 1}, es_kernel_store:append(?STORE, ?STREAM_A, 0, [FirstEvent])),
    {ok, Pid} = es_projection:start(
        ?STORE,
        es_projection_collect,
        #{checkpoint_store => es_projection_checkpoint_ets, poll_interval => 60000}
    ),
    try
        assert_checkpoint(Pid, 0),
        WithoutSnapshots = es_kernel_store:new(es_store_ets),
        ?assertEqual(
            {ok, 2}, es_kernel_store:append(WithoutSnapshots, ?STREAM_A, 1, [SecondEvent])
        ),
        assert_checkpoint(Pid, 1)
    after
        es_projection:stop(collect_projection)
    end.

managed_runner_recovers_after_scope_restart() ->
    FirstEvent = es_projection_fixture:event(?STREAM_A, 1, created),
    SecondEvent = es_projection_fixture:event(?STREAM_A, 2, updated),
    ?assertEqual({ok, 1}, es_kernel_store:append(?STORE, ?STREAM_A, 0, [FirstEvent])),
    {ok, Pid} = es_projection:start(
        ?STORE,
        es_projection_collect,
        #{checkpoint_store => es_projection_checkpoint_ets, poll_interval => 60000}
    ),
    try
        assert_checkpoint(Pid, 0),
        Service = whereis(es_kernel_notification),
        Ref = monitor(process, Service),
        ok = gen_server:stop(es_kernel_notification_pg),
        receive
            {'DOWN', Ref, process, Service, normal} -> ok
        after 1000 ->
            error(service_did_not_stop)
        end,
        await_restart(Service),
        es_projection_fixture:await_subscription(Pid),
        ?assertEqual({ok, 2}, es_kernel_store:append(?STORE, ?STREAM_A, 1, [SecondEvent])),
        assert_checkpoint(Pid, 1)
    after
        es_projection:stop(Pid)
    end.

scope_isolation() ->
    Scope = whereis(es_kernel_notification_pg),
    ?assert(is_pid(Scope)),
    ?assertNotEqual(whereis(pg), Scope).

managed_runner_start_is_idempotent() ->
    {ok, Pid} = es_projection:start(
        ?STORE, es_projection_collect, #{
            checkpoint_store => es_projection_checkpoint_ets, poll_interval => 20
        }
    ),
    ?assertEqual(
        {ok, Pid},
        es_projection:start(
            ?STORE,
            es_projection_collect,
            #{checkpoint_store => es_projection_checkpoint_ets, poll_interval => 20}
        )
    ),
    ?assertEqual(ok, es_projection:stop(collect_projection)).

managed_runner_ignores_stale_subscription_messages() ->
    {ok, Pid} = es_projection:start(
        ?STORE,
        es_projection_collect,
        #{checkpoint_store => es_projection_checkpoint_ets, poll_interval => 60000}
    ),
    try
        es_projection_fixture:await_subscription(Pid),
        Pid ! retry_subscription,
        Pid ! unexpected_message,
        {error, unknown_call} = gen_server:call(Pid, barrier),
        Event = es_projection_fixture:event(?STREAM_A, 1, created),
        ?assertEqual({ok, 1}, es_kernel_store:append(?STORE, ?STREAM_A, 0, [Event])),
        assert_checkpoint(Pid, 0)
    after
        es_projection:stop(Pid)
    end.

dead_runner_is_removed_from_registry() ->
    {ok, Pid} = es_projection:start(
        ?STORE, es_projection_failing, #{
            checkpoint_store => es_projection_checkpoint_ets, poll_interval => 20
        }
    ),
    ?assertEqual({ok, Pid}, es_projection:lookup(failing_projection)),
    Ref = monitor(process, Pid),
    Event = es_projection_fixture:event(?STREAM_A, 1, fail),
    ?assertEqual({ok, 1}, es_kernel_store:append(?STORE, ?STREAM_A, 0, [Event])),
    receive
        {'DOWN', Ref, process, Pid, {handle_event_failed, 0, boom}} -> ok
    after 1000 ->
        error(runner_did_not_stop)
    end,
    await_removal(Pid).

%% A monitor in the test can fire before the manager's or supervisor's.
await_removal(Pid) ->
    case es_projection:lookup(failing_projection) of
        {error, not_found} -> ok;
        {ok, Pid} -> await_removal(Pid)
    end.

await_restart(Old) ->
    Children = supervisor:which_children(es_projection_root_sup),
    case lists:keyfind(es_kernel_notification, 1, Children) of
        {_, Pid, worker, _} when is_pid(Pid), Pid =/= Old -> ok;
        _ -> await_restart(Old)
    end.

assert_checkpoint(Pid, Position) ->
    %% Drain the notification request, then the wake-up sent by that request.
    _ = sys:get_state(es_kernel_notification),
    {error, unknown_call} = gen_server:call(Pid, barrier),
    ?assertEqual({ok, Position}, es_projection_checkpoint_ets:load_checkpoint(collect_projection)).
