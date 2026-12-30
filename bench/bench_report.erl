-module(bench_report).
-moduledoc "Summarize independent repetitions without pooling their latency samples.".
-export([environment/0, summarize/1, scaling/1, print/1, save/1]).

environment() ->
    Status = os:cmd("git status --porcelain"),
    #{
        timestamp => list_to_binary(
            calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])
        ),
        git_sha => command("git rev-parse HEAD"),
        dirty => Status =/= [],
        worktree_entries => length(string:lexemes(Status, "\n")),
        otp => command_otp(),
        erts => info(version),
        architecture => info(system_architecture),
        os => command("uname -sr"),
        processors => erlang:system_info(logical_processors_available),
        vm => maps:from_list([
            {K, erlang:system_info(K)}
         || K <- [
                schedulers,
                schedulers_online,
                dirty_cpu_schedulers_online,
                dirty_io_schedulers,
                thread_pool_size,
                scheduler_bind_type,
                emu_flavor,
                process_limit,
                port_limit,
                wordsize
            ]
        ]),
        vm_flags => maps:from_list([
            {K, list_to_binary(V)}
         || K <- ['S', 'A', 'SDcpu', 'SDio', 'P', 'Q', 'K'],
            {ok, [[V]]} <- [init:get_argument(K)],
            re:run(V, "^[0-9:]+$", [{capture, none}]) =:= match
        ])
    }.

command(Cmd) -> unicode:characters_to_binary(string:trim(os:cmd(Cmd))).
info(Key) -> list_to_binary(erlang:system_info(Key)).
command_otp() ->
    Release = erlang:system_info(otp_release),
    case file:read_file(filename:join([code:root_dir(), "releases", Release, "OTP_VERSION"])) of
        {ok, Bin} -> string:trim(Bin);
        _ -> list_to_binary(Release)
    end.

summarize([#{rates := Rates} | _] = Trials) ->
    maps:map(
        fun(Op, _) ->
            Rows = [maps:get(Op, R) || #{rates := R} <- Trials],
            Speeds = [S || #{successful_s := S} <- Rows],
            Latencies = [
                H
             || #{latency := L} <- Trials, #{operation := K, outcome := success} = H <- L, K =:= Op
            ],
            Tail =
                case Latencies of
                    [] ->
                        #{};
                    _ ->
                        maps:from_list([
                            {K, median([maps:get(K, H) || H <- Latencies])}
                         || K <- [median_ns, p95_ns, p99_ns, max_ns]
                        ])
                end,
            Events =
                case Op of
                    replay -> [S || #{read_events_s := S} <- Trials];
                    _ -> [S || #{published_events_s := S} <- Rows]
                end,
            Tail#{
                successful_s => median(Speeds),
                min_s => lists:min(Speeds),
                max_s => lists:max(Speeds),
                events_s => median(Events),
                attempts_s => median([S || #{attempts_s := S} <- Rows]),
                conflicts => lists:sum([N || #{conflicts := N} <- Rows])
            }
        end,
        Rates
    ).

median(Items) ->
    Sorted = lists:sort(Items),
    N = length(Sorted),
    (lists:nth((N + 1) div 2, Sorted) + lists:nth(N div 2 + 1, Sorted)) / 2.

scaling(Cases) ->
    Speeds = [
        {W, Hz}
     || #{
            config := #{scenario := concurrent_append, writers := W},
            summary := #{append := #{successful_s := Hz}}
        } <- Cases
    ],
    case Speeds of
        [{1, Base} | _] ->
            {Peak, At} = lists:max([{S, W} || {W, S} <- Speeds]),
            [scale(C, Base, Peak, At) || C <- Cases];
        _ ->
            Cases
    end.

scale(
    #{
        config := #{scenario := concurrent_append, writers := W},
        summary := #{append := #{successful_s := S}}
    } = C,
    Base,
    Peak,
    At
) ->
    C#{
        scaling => #{
            speedup => S / Base,
            efficiency => S / Base / W,
            peak_writers => At,
            fraction_of_peak => S / Peak
        }
    };
scale(C, _, _, _) ->
    C.

print(Cases) ->
    io:format(
        "~-35s ~3s ~3s ~5s ~5s ~7s ~11s ~10s ~10s ~10s ~8s ~8s ~8s~n",
        [
            "scenario/variant:operation",
            "W",
            "R",
            "B/P",
            "bytes",
            "history",
            "success/s",
            "events/s",
            "p50 us",
            "p99 us",
            "conflict",
            "speedup",
            "eff."
        ]
    ),
    lists:foreach(fun print_case/1, Cases).

print_case(#{config := C, summary := Summary} = Case) ->
    maps:foreach(
        fun(Op, S) ->
            Label =
                case maps:get(variant, C) of
                    Op -> label(C);
                    _ -> label(C) ++ ":" ++ atom_to_list(Op)
                end,
            {Speedup, Efficiency} =
                case Case of
                    #{scaling := #{speedup := X, efficiency := E}} ->
                        {io_lib:format("~.4f", [X]), io_lib:format("~.4f", [E])};
                    _ ->
                        {"-", "-"}
                end,
            Dimension =
                case Op of
                    A when A =:= append; A =:= lookup_append -> integer_to_list(maps:get(batch, C));
                    A when A =:= replay; A =:= read_stream; A =:= read_all ->
                        integer_to_list(maps:get(page, C));
                    _ ->
                        "-"
                end,
            io:format(
                "~-35s ~3B ~3B ~5s ~5B ~7B ~11s ~10s ~10s ~10s ~8B ~8s ~8s~n",
                [
                    Label,
                    maps:get(writers, C),
                    maps:get(readers, C),
                    Dimension,
                    maps:get(payload, C),
                    maps:get(history, C),
                    fmt(maps:get(successful_s, S)),
                    fmt(maps:get(events_s, S)),
                    us(median_ns, S),
                    us(p99_ns, S),
                    maps:get(conflicts, S),
                    Speedup,
                    Efficiency
                ]
            )
        end,
        Summary
    );
print_case(#{config := C, status := Status, reason := Why}) ->
    io:format("~s ~s (W=~B H=~B): ~p~n", [
        Status, label(C), maps:get(writers, C), maps:get(history, C), Why
    ]).

label(#{scenario := horizons, op := Op, variant := V}) ->
    atom_to_list(Op) ++ "/" ++ atom_to_list(V);
label(#{scenario := S, variant := V}) ->
    atom_to_list(S) ++ "/" ++ atom_to_list(V).
us(Key, S) ->
    case maps:find(Key, S) of
        error -> "-";
        {ok, N} -> fmt(N / 1000)
    end.
fmt(N) when N >= 1000 -> integer_to_list(round(N));
fmt(N) -> lists:flatten(io_lib:format("~.2f", [float(N)])).

save(Report) ->
    File = filename:join(
        "_build/bench/results", integer_to_list(erlang:system_time(microsecond)) ++ ".json"
    ),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, [json:encode(Report), $\n], [exclusive]),
    io:format("JSON: ~s~n", [File]).
