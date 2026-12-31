-module(es_xp_assembly_tests).

-include_lib("eunit/include/eunit.hrl").

assembly_test_() ->
    Native = [
        {"minimal ETS, no optional services", #{event_store => es_store_ets}},
        {"File journal and snapshots", #{
            event_store => es_store_file,
            snapshot_store => es_store_file,
            snapshot_interval => 1,
            projection => true
        }},
        {"Mnesia journal and snapshots", #{
            event_store => es_store_mnesia,
            snapshot_store => es_store_mnesia,
            snapshot_interval => 1,
            projection => true
        }},
        {"passivation disabled", #{
            event_store => es_store_ets,
            snapshot_store => es_store_ets,
            snapshot_interval => 1,
            inactivity_timeout => infinity,
            projection => true
        }},
        {"voluntary passivation", #{
            event_store => es_store_ets,
            inactivity_timeout => 500,
            passivation => true
        }},
        {"snapshots disabled", #{
            event_store => es_store_ets,
            snapshot_interval => 0,
            projection => true
        }},
        {"notifications disabled", #{
            event_store => es_store_ets,
            snapshot_store => es_store_ets,
            snapshot_interval => 1,
            projection => true,
            notifications_disabled => true
        }},
        {"WASM guest and projection", #{
            event_store => es_store_ets,
            projection => true,
            wasm => true
        }}
    ],
    Postgres =
        case os:getenv("ES_POSTGRES_TEST") of
            "true" ->
                [
                    {"PostgreSQL host", #{
                        event_store => es_store_postgres,
                        snapshot_store => es_store_postgres,
                        snapshot_interval => 1,
                        projection => true
                    }},
                    {"PostgreSQL events and ETS snapshots", #{
                        event_store => es_store_postgres,
                        snapshot_store => es_store_ets,
                        snapshot_interval => 1,
                        projection => true
                    }}
                ];
            _ ->
                []
        end,
    [
        {Name, {timeout, 60, fun() -> run_case(Options) end}}
     || {Name, Options} <- Native ++ Postgres
    ].

run_case(Options) ->
    _ = application:load(es_kernel),
    _ = application:load(es_store_postgres),
    KernelKeys = [event_store, snapshot_store, snapshot_interval, inactivity_timeout],
    PgKeys = [host, port, database, username, password],
    KernelEnv = save_env(es_kernel, KernelKeys),
    PgEnv = save_env(es_store_postgres, PgKeys),
    Backend = maps:get(event_store, Options),
    Pg = Backend =:= es_store_postgres,
    FileEnv = save_env(es_store_file, [root_dir]),
    MnesiaEnv = save_env(mnesia, [dir]),
    Dir = filename:join([
        "_build",
        "test",
        "assembly",
        binary_to_list(
            binary:encode_hex(crypto:strong_rand_bytes(12), lowercase)
        )
    ]),
    Db =
        case Pg of
            true -> create_database();
            false -> undefined
        end,
    try
        lists:foreach(fun(Key) -> application:unset_env(es_kernel, Key) end, KernelKeys),
        maps:foreach(
            fun
                (projection, _) -> ok;
                (wasm, _) -> ok;
                (passivation, _) -> ok;
                (notifications_disabled, _) -> ok;
                (Key, Value) -> ok = application:set_env(es_kernel, Key, Value)
            end,
            Options
        ),
        case Pg of
            true -> configure_postgres(Db);
            false -> ok
        end,
        case Backend of
            es_store_file ->
                ok = application:set_env(es_store_file, root_dir, Dir);
            es_store_mnesia ->
                ok = application:set_env(mnesia, dir, Dir),
                {ok, _} = application:ensure_all_started(es_store_mnesia);
            _ ->
                ok
        end,
        Stores = lists:usort([
            maps:get(event_store, Options)
            | case maps:find(snapshot_store, Options) of
                {ok, S} -> [S];
                error -> []
            end
        ]),
        lists:foreach(fun(S) -> ok = S:start() end, Stores),
        ok = es_kernel_registry:register(
            bank_account,
            #{domain => #{runtime => erlang, module => bank_account_aggregate}}
        ),
        {ok, _} = application:ensure_all_started(es_kernel),
        exercise(Options),
        maybe_wasm(Options)
    after
        _ = application:stop(es_kernel),
        _ = application:stop(es_runtime_wasm),
        _ = es_store_ets:stop(),
        case Backend of
            es_store_file ->
                ok = es_store_file:stop();
            es_store_mnesia ->
                ok = application:stop(es_store_mnesia),
                ok = application:stop(mnesia);
            _ ->
                ok
        end,
        case Pg of
            true ->
                _ = es_store_postgres:stop(),
                drop_database(Db);
            false ->
                ok
        end,
        restore_env(es_kernel, KernelEnv),
        restore_env(es_store_postgres, PgEnv),
        restore_env(es_store_file, FileEnv),
        restore_env(mnesia, MnesiaEnv),
        case file:del_dir_r(Dir) of
            ok -> ok;
            {error, enoent} -> ok
        end
    end.

exercise(Options) ->
    Id = crypto:strong_rand_bytes(16),
    Stream = {bank_account, Id},
    Command = es_contract_command_envelope:new(
        Stream,
        es_contract_command:new(deposit, 1, #{amount => 73}),
        #{expected_revision => 0, metadata => #{origin => assembly}}
    ),
    ?assertEqual({committed, 1}, es_kernel:dispatch(Command)),
    Pid = worker(Stream),
    ?assertMatch({state, _, {materialization, #{balance := 73}, 1}}, sys:get_state(Pid)),
    Store = maps:get(event_store, Options),
    {ok, [Event]} = Store:read_stream(Stream, {1, 2}, 10),
    ?assertMatch(
        #{
            headers := #{sequence := 1},
            metadata := #{origin := assembly},
            data := #{type := deposited, payload := #{amount := 73}}
        },
        Event
    ),
    ?assertEqual({ok, 1}, Store:head(Stream)),
    case maps:find(snapshot_store, Options) of
        {ok, SnapshotStore} ->
            ?assertMatch(
                {ok, #{headers := #{revision := 1}, data := #{balance := 73}}},
                SnapshotStore:load_latest(Stream, 1)
            );
        error ->
            ok
    end,
    maybe_project(Options, Id),
    Ref = monitor(process, Pid),
    case maps:get(passivation, Options, false) of
        true -> ok;
        false -> exit(Pid, kill)
    end,
    receive
        {'DOWN', Ref, process, Pid, Reason} ->
            case maps:get(passivation, Options, false) of
                true -> ?assertEqual(normal, Reason);
                false -> ?assertEqual(killed, Reason)
            end
    after 5000 -> error(worker_not_terminated)
    end,
    ?assertEqual(already_committed, es_kernel:dispatch(Command)),
    Pid2 = worker(Stream),
    ?assertNotEqual(Pid, Pid2),
    ?assertMatch({state, _, {materialization, #{balance := 73}, 1}}, sys:get_state(Pid2)),
    ?assertEqual({ok, [Event]}, Store:read_stream(Stream, {1, 2}, 10)),
    ok = application:stop(es_kernel),
    {ok, _} = application:ensure_all_started(es_kernel),
    ?assertEqual(already_committed, es_kernel:dispatch(Command)),
    Pid3 = worker(Stream),
    ?assertMatch({state, _, {materialization, #{balance := 73}, 1}}, sys:get_state(Pid3)),
    ?assertEqual({ok, 1}, Store:head(Stream)),
    ?assertEqual({ok, [Event]}, Store:read_stream(Stream, {1, 2}, 10)).

worker(Stream) ->
    {ok, Instance} = es_kernel_instance:current(),
    Sup = es_kernel_instance:aggregate_sup(Instance),
    {ok, {Stream, Pid, worker, _}} = supervisor:which_child(Sup, Stream),
    Pid.

maybe_project(#{projection := true} = Options, Id) ->
    {ok, _} = application:ensure_all_started(es_projection),
    case maps:get(notifications_disabled, Options, false) of
        true -> ok = supervisor:terminate_child(es_projection_root_sup, es_kernel_notification);
        false -> ok
    end,
    {ok, View} = es_xp_balance_view:start_link(),
    unlink(View),
    try
        {ok, Instance} = es_kernel_instance:current(),
        Store = es_kernel_instance:store(Instance),
        {ok, Runner} = es_projection:start_link(Store, bank_account_balance_projection, #{
            checkpoint_store => es_xp_balance_view, poll_interval => 20
        }),
        unlink(Runner),
        try
            _ = sys:get_state(Runner),
            {ok, 73, Position} = es_xp_balance_view:balance(Id),
            ?assert(is_integer(Position))
        after
            gen_server:stop(Runner)
        end
    after
        gen_server:stop(View),
        application:stop(es_projection)
    end;
maybe_project(_, _) ->
    ok.

maybe_wasm(#{wasm := true}) ->
    Qjs = pinned_qjs(),
    {ok, _} = application:ensure_all_started(es_runtime_wasm),
    Source = filename:join(code:priv_dir(es_xp), "promotion_campaign.js"),
    ok = es_kernel_registry:register(assembly_wasm_campaign, #{
        domain => #{
            runtime => es_runtime_wasm_qjs,
            module => Qjs,
            source => Source,
            snapshot_version => 1,
            timeout => 5000,
            limits => #{fuel => infinity, max_memory_pages => 4096}
        }
    }),
    Stream = {assembly_wasm_campaign, crypto:strong_rand_bytes(16)},
    Command = es_contract_command_envelope:new(
        Stream,
        es_contract_command:new(<<"open_campaign">>, 1, #{<<"budget">> => 73}),
        #{expected_revision => 0}
    ),
    ?assertEqual({committed, 1}, es_kernel:dispatch(Command)),
    Pid = worker(Stream),
    {state, _, {materialization, State, 1}} = sys:get_state(Pid),
    ?assertMatch(#{<<"status">> := <<"open">>, <<"budget_remaining">> := 73}, State),
    {ok, [Event]} = es_store_ets:read_stream(Stream, {1, 2}, 10),
    ?assertMatch(#{data := #{type := <<"campaign_opened">>}}, Event),
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after 5000 -> error(worker_not_terminated)
    end,
    ?assertEqual(already_committed, es_kernel:dispatch(Command)),
    ?assertMatch({state, _, {materialization, State, 1}}, sys:get_state(worker(Stream))),
    ok = application:stop(es_kernel),
    {ok, _} = application:ensure_all_started(es_kernel),
    ?assertEqual(already_committed, es_kernel:dispatch(Command)),
    ?assertMatch({state, _, {materialization, State, 1}}, sys:get_state(worker(Stream))),
    ?assertEqual({ok, [Event]}, es_store_ets:read_stream(Stream, {1, 2}, 10));
maybe_wasm(_) ->
    ok.

pinned_qjs() ->
    Path = filename:join(filename:basedir(user_cache, "es_kernel_wasm_test"), "qjs.wasm"),
    Hash = binary:decode_hex(
        <<"b8451261a244b7bc62ae95acb43882044aed2f3d5f08355889252b418ec89231">>
    ),
    case file:read_file(Path) of
        {ok, Bytes} ->
            ?assertEqual(Hash, crypto:hash(sha256, Bytes)),
            Path;
        {error, Reason} ->
            error({pinned_quickjs_fixture_required, Path, Reason})
    end.

save_env(App, Keys) -> [{Key, application:get_env(App, Key)} || Key <- Keys].

restore_env(App, Env) ->
    lists:foreach(
        fun
            ({Key, {ok, Value}}) -> application:set_env(App, Key, Value);
            ({Key, undefined}) -> application:unset_env(App, Key)
        end,
        Env
    ).

create_database() ->
    Name = "es_test_" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12), lowercase)),
    admin("CREATE DATABASE " ++ Name ++ " TEMPLATE template0"),
    Name.

drop_database("es_test_" ++ _ = Name) ->
    admin("DROP DATABASE " ++ Name ++ " WITH (FORCE)").

admin(Sql) ->
    {ok, C} = epgsql:connect(connection_options(env("ES_POSTGRES_TEST_DATABASE", "es_xp"))),
    try
        {ok, [], []} = epgsql:squery(C, Sql)
    after
        epgsql:close(C)
    end.

configure_postgres(Name) ->
    Settings = [
        {host, unicode:characters_to_binary(env("ES_POSTGRES_TEST_HOST", "127.0.0.1"))},
        {port, env("ES_POSTGRES_TEST_PORT", "5432")},
        {database, Name},
        {username, env("ES_POSTGRES_TEST_USERNAME", "es_xp")},
        {password, env("ES_POSTGRES_TEST_PASSWORD", "es_xp")}
    ],
    lists:foreach(
        fun({Key, Value}) -> ok = application:set_env(es_store_postgres, Key, Value) end, Settings
    ).

connection_options(Name) ->
    [
        {host, env("ES_POSTGRES_TEST_HOST", "127.0.0.1")},
        {port, list_to_integer(env("ES_POSTGRES_TEST_PORT", "5432"))},
        {database, Name},
        {username, env("ES_POSTGRES_TEST_USERNAME", "es_xp")},
        {password, env("ES_POSTGRES_TEST_PASSWORD", "es_xp")}
    ].

env(Key, Default) ->
    case os:getenv(Key) of
        false -> Default;
        Value -> Value
    end.
