-module(bench_store).
-moduledoc "Fresh journals for a standalone benchmark VM. Never adopt a configured journal.".
-export([with/2]).

with(ets, Run) ->
    start(es_store_ets, Run, fun() -> #{storage => volatile} end);
with(file, Run) ->
    temporary(fun(Dir) ->
        ok = application:set_env(es_store_file, root_dir, Dir),
        start(es_store_file, Run, fun() ->
            #{
                storage => replacement,
                journal_bytes => filelib:file_size(filename:join(Dir, "event_log.dat"))
            }
        end)
    end);
with(mnesia, Run) ->
    temporary(fun(Dir) ->
        no = mnesia:system_info(is_running),
        ok = application:set_env(mnesia, dir, Dir),
        ok = application:set_env(mnesia, schema_location, ram),
        ok = application:start(mnesia),
        try
            start(es_store_mnesia, Run, fun() -> #{storage => ram_copies} end)
        after
            ok = application:stop(mnesia)
        end
    end);
with(postgres, Run) ->
    {ok, _} = application:ensure_all_started(epgsql),
    Options = [
        {host, os:getenv("ES_POSTGRES_TEST_HOST", "127.0.0.1")},
        {port, list_to_integer(os:getenv("ES_POSTGRES_TEST_PORT", "5432"))},
        {username, os:getenv("ES_POSTGRES_TEST_USERNAME", "es_xp")},
        {password, os:getenv("ES_POSTGRES_TEST_PASSWORD", "es_xp")}
    ],
    Admin = os:getenv("ES_POSTGRES_TEST_DATABASE", "es_xp"),
    case epgsql:connect([{database, Admin}, {timeout, 5000} | Options]) of
        {ok, C} ->
            try
                database(C, Options, Run)
            after
                epgsql:close(C)
            end;
        {error, _} ->
            throw({unavailable, postgres_connection})
    end.

name() -> "es_bench_" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12), lowercase)).

temporary(Fun) ->
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"), name()),
    ok = file:make_dir(Dir),
    try
        Fun(Dir)
    after
        ok = file:del_dir_r(Dir)
    end.

start(Store, Run, Info) ->
    false = lists:keymember(Store, 1, application:which_applications()),
    try
        ok = Store:start(),
        {ok, empty} = Store:global_head(),
        Result = Run(Store),
        Result#{backend_info => Info()}
    after
        ok = Store:stop()
    end.

database(C, Options, Run) ->
    Name = name(),
    case epgsql:squery(C, "CREATE DATABASE " ++ Name ++ " TEMPLATE template0") of
        {ok, [], []} ->
            try
                Config = [{database, Name} | Options],
                ok = application:set_env([{es_store_postgres, Config}]),
                start(es_store_postgres, Run, fun() -> settings(Config) end)
            after
                {ok, [], []} = epgsql:squery(C, "DROP DATABASE " ++ Name ++ " WITH (FORCE)")
            end;
        {error, _} ->
            throw({unavailable, postgres_create_database})
    end.

settings(Config) ->
    {ok, C} = epgsql:connect(Config),
    try
        {ok, _, [{Version, Sync, Commit, Full, Bytes}]} = epgsql:squery(
            C,
            "SELECT current_setting('server_version'), current_setting('fsync'), "
            "current_setting('synchronous_commit'), current_setting('full_page_writes'), "
            "pg_total_relation_size('es_events')"
        ),
        #{
            version => Version,
            fsync => Sync,
            synchronous_commit => Commit,
            full_page_writes => Full,
            relation_bytes => binary_to_integer(Bytes),
            pool_limit => 4
        }
    after
        epgsql:close(C)
    end.
