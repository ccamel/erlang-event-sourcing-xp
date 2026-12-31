-module(es_kernel_config_tests).

-include_lib("eunit/include/eunit.hrl").

-define(MAX_TIMEOUT, 4294967295).

minimal_environment_test() ->
    {ok, Config} = load(#{event_store => es_store_ets}),
    ?assertEqual(es_kernel_store:new(es_store_ets), maps:get(store, Config)),
    ?assertMatch(
        #{
            aggregate_options := #{
                inactivity_timeout := 5000, snapshot_interval := 0, snapshot_timeout := 1000
            },
            resolution_options := #{
                resolution_timeout := 5000,
                max_waiters_per_resolution := 1024,
                max_pending_resolutions := 1024
            },
            dispatch_timeout := 5000,
            drain_timeout := 5000,
            recovery_timeout := 5000
        },
        Config
    ).

configured_policies_test() ->
    %% Neither backend needs to be running to select it.
    {ok, Config} = load(#{
        event_store => es_store_ets,
        snapshot_store => es_kernel_store_snapshot_stub,
        snapshot_interval => 17,
        snapshot_timeout => 1,
        inactivity_timeout => infinity,
        dispatch_timeout => ?MAX_TIMEOUT,
        drain_timeout => 1,
        recovery_timeout => 32,
        resolution_timeout => 27,
        max_waiters_per_resolution => 1,
        max_pending_resolutions => 2,
        max_snapshot_tasks => 3
    }),
    ?assertMatch(
        #{
            store := #{
                event_store := es_store_ets, snapshot_store := es_kernel_store_snapshot_stub
            },
            aggregate_options := #{
                inactivity_timeout := infinity, snapshot_interval := 17, snapshot_timeout := 1
            },
            resolution_options := #{
                resolution_timeout := 27,
                max_waiters_per_resolution := 1,
                max_pending_resolutions := 2
            },
            dispatch_timeout := ?MAX_TIMEOUT,
            drain_timeout := 1,
            recovery_timeout := 32,
            max_snapshot_tasks := 3
        },
        Config
    ).

invalid_store_test() ->
    ?assertEqual({error, {invalid_configuration, {missing_option, event_store}}}, load(#{})),
    ?assertMatch(
        {error, {invalid_configuration, {module_unavailable, event_store, _, _}}},
        load(#{event_store => es_kernel_nonexistent_store})
    ),
    ?assertMatch(
        {error, {invalid_configuration, {missing_callbacks, event_store, _, [_ | _]}}},
        load(#{event_store => es_kernel_store_snapshot_stub})
    ),
    ?assertMatch(
        {error, {invalid_configuration, {missing_callbacks, snapshot_store, _, [_ | _]}}},
        load(#{event_store => es_store_ets, snapshot_store => lists})
    ).

unknown_environment_option_test_() ->
    [
        ?_assertEqual(
            {error, {invalid_configuration, {unknown_option, Key}}},
            load(#{event_store => es_store_ets, Key => Value})
        )
     || {Key, Value} <- [{dispatch_timout, 10}, {now_fun, fun() -> 7 end}]
    ].

invalid_values_test_() ->
    Timers = [
        dispatch_timeout, drain_timeout, recovery_timeout, resolution_timeout, snapshot_timeout
    ],
    Limits = [max_waiters_per_resolution, max_pending_resolutions, max_snapshot_tasks],
    TooLarge = ?MAX_TIMEOUT + 1,
    [
        ?_assertEqual(
            {error, {invalid_configuration, {invalid_option, Key, Value}}},
            load(#{event_store => es_store_ets, Key => Value})
        )
     || {Keys, Values} <- [
            {Timers, [0, -1, infinity, 1.0, TooLarge]},
            {Limits, [0, -1, infinity, 1.0]},
            {[inactivity_timeout], [-1, 1.0, TooLarge]},
            {[snapshot_interval], [-1, 1.0, infinity]},
            {[event_store, snapshot_store], [42]}
        ],
        Key <- Keys,
        Value <- Values
    ].

worker_options_test() ->
    Clock = fun() -> 37 end,
    ?assertEqual(
        {ok, #{
            inactivity_timeout => 0,
            snapshot_interval => 0,
            snapshot_timeout => ?MAX_TIMEOUT,
            now_fun => Clock
        }},
        es_kernel_config:aggregate_options(#{
            now_fun => Clock, inactivity_timeout => 0, snapshot_timeout => ?MAX_TIMEOUT
        })
    ),
    {ok, #{now_fun := DefaultClock}} = es_kernel_config:aggregate_options(#{}),
    ?assert(is_integer(DefaultClock())).

invalid_worker_options_test() ->
    ?assertEqual({error, not_a_map}, es_kernel_config:aggregate_options([])),
    ?assertEqual(
        {error, {unknown_option, timeout}}, es_kernel_config:aggregate_options(#{timeout => 20})
    ),
    ?assertMatch(
        {error, {invalid_option, now_fun, _}},
        es_kernel_config:aggregate_options(#{now_fun => fun erlang:abs/1})
    ).

load(Env) ->
    Previous = application:get_all_env(es_kernel),
    try
        set_env(maps:to_list(Env)),
        es_kernel_config:load()
    after
        set_env(Previous)
    end.

set_env(Env) ->
    lists:foreach(
        fun({Key, _}) -> ok = application:unset_env(es_kernel, Key) end,
        application:get_all_env(es_kernel)
    ),
    ok = application:set_env([{es_kernel, Env}]).
