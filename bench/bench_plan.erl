-module(bench_plan).
-moduledoc "One-factor sweeps; no implicit Cartesian product of environment overrides.".
-export([list/0, parse/3, cases/4, skip/1]).

backends() ->
    [
        {ets, "volatile ETS"},
        {file, "whole-journal file replacement"},
        {mnesia, "single-node RAM tables"},
        {postgres, "disposable PostgreSQL database"}
    ].
scenarios() ->
    [
        {append, "sequential batches"},
        {concurrent_append, "independent writer scaling"},
        {contended_append, "same-stream revision races"},
        {membership, "command lookups and lookup + append"},
        {horizons, "stream and global heads under publication"},
        {replay, "bounded stream pages"},
        {global_replay, "interleaved global pages and reader interference"}
    ].
profiles() ->
    [
        {smoke, "small fixtures, one repetition"},
        {standard, "local characterization (default)"},
        {extended, "history, payload and writer-count sweeps"}
    ].

list() ->
    [
        begin
            io:format("~s~n", [Title]),
            [io:format("  ~-20s ~s~n", [K, D]) || {K, D} <- Rows]
        end
     || {Title, Rows} <- [
            {"Backends", backends()},
            {"Scenarios", [{all, "all scenarios"} | scenarios()]},
            {"Profiles", profiles()}
        ]
    ],
    io:format("just bench-store BACKEND [SCENARIO [PROFILE]] | just bench-store-all [PROFILE]~n").

parse(B, S, P) ->
    Bs = select(backend, B, backends()),
    Ss = select(scenario, S, scenarios()),
    Profile = parse_name(profile, P, profiles()),
    Keys = [
        writers,
        readers,
        streams,
        history,
        batch,
        payload,
        page,
        warmup_ms,
        operations,
        repetitions,
        seed
    ],
    Options = maps:from_list([
        {K, number(K, V)}
     || K <- Keys,
        V <- [os:getenv("BENCH_" ++ string:uppercase(atom_to_list(K)))],
        V =/= false
    ]),
    {Bs, Ss, Profile, Options}.

select(_, "all", Names) -> [K || {K, _} <- Names];
select(Kind, Value, Names) -> [parse_name(Kind, Value, Names)].
parse_name(Kind, Value, Names) ->
    case [K || {K, _} <- Names, atom_to_list(K) =:= Value] of
        [K] -> K;
        [] -> throw({invalid, Kind, Value})
    end.

number(K, Value) ->
    case string:to_integer(Value) of
        {N, []} when N > 0; N =:= 0, K =:= warmup_ms; N =:= 0, K =:= seed; N =:= 0, K =:= history ->
            N;
        _ ->
            throw({invalid, K, Value})
    end.

cases(B, Scenarios, P, Overrides) ->
    {History, Writes, Reads, Passes, Reps, Warm} =
        case {B, P} of
            {_, smoke} -> {60, 3, 5, 1, 1, 1};
            {file, _} -> {100, 5, 50, 2, 3, 3};
            {_, standard} -> {1000, 200, 500, 3, 3, 5};
            {_, extended} -> {1000, 500, 2000, 5, 5, 10}
        end,
    Base = #{
        backend => B,
        profile => P,
        history => History,
        payload => 100,
        streams => 1,
        batch => 1,
        page => 100,
        seed => 1729,
        writers => 0,
        readers => 1,
        warmup_ms => Warm,
        repetitions => Reps,
        operations => Reads
    },
    Limits = #{writes => Writes, passes => Passes},
    [
        configure(maps:merge(Base#{scenario => S}, Row), Overrides)
     || S <- Scenarios,
        Row <- rows(S, P, Limits, Overrides)
    ].

configure(#{history := H, writers := W, readers := R} = C, O) ->
    %% Do not turn an idle control into a mixed workload, or a sequential
    %% experiment into a multi-writer run. Sweep axes are handled in rows/4.
    O1 = maps:with([payload, batch, page, operations, seed, warmup_ms, repetitions], O),
    O2 =
        case maps:get(scenario, C) of
            global_replay -> maps:merge(O1, maps:with([streams], O));
            _ -> O1
        end,
    Config = maps:merge(C, O2),
    Config#{
        history := maps:get(history, O, H),
        writers := W,
        readers :=
            case R of
                0 -> 0;
                _ -> maps:get(readers, O, R)
            end
    }.

rows(append, P, #{writes := N}, O) ->
    Batches = axis(
        batch,
        O,
        case P of
            smoke -> [1, 10];
            _ -> [1, 10, 100]
        end
    ),
    Base = write(sequential, 1, N),
    [Base#{batch => B} || B <- Batches] ++
        [Base#{payload => Bytes} || Bytes <- extra(P, payload, O, [1024, 10240])] ++
        [Base#{history => H} || H <- extra(P, history, O, [1000, 100000])];
rows(concurrent_append, P, #{writes := N}, O) ->
    Counts =
        case P of
            smoke -> [1, 2];
            standard -> [1, 2, 4, 8];
            extended -> [1, 2, 4, 8, 16, 32, 64]
        end,
    [write(distinct, W, N) || W <- lists:usort([1 | axis(writers, O, Counts)])];
rows(contended_append, _, #{writes := N}, O) ->
    [(write(contended, maps:get(writers, O, 2), N))#{streams := 1}];
rows(membership, P, #{writes := N}, O) ->
    [#{op => membership, variant => V} || V <- [first, last, uniform, unknown, other_stream]] ++
        [maps:remove(history, write(lookup_append, 1, N))] ++
        [
            #{op => membership, variant => uniform, history => H}
         || H <- extra(P, history, O, [100000, 1000000])
        ];
rows(horizons, _, #{writes := N}, O) ->
    W = maps:get(writers, O, 2),
    [
        #{op => Op, variant => V, writers => K, streams => Streams, operations => N}
     || Op <- [head, global_head],
        {V, K, Streams} <- [{idle, 0, 1}, {same, 1, 1}, {independent, W, W + 1}]
    ];
rows(replay, P, #{passes := K, writes := N}, O) ->
    [#{op => read_stream, variant => full, page => L, operations => K} || L <- pages(P, O)] ++
        [#{op => read_stream, variant => V, operations => K} || V <- [suffix, interval]] ++
        [#{op => read_stream, variant => live, writers => 1, operations => N}];
rows(global_replay, P, #{passes := K, writes := N}, O) ->
    W = maps:get(writers, O, 2),
    Base = #{op => read_all, streams => max(4, W), variant => full, operations => K},
    [Base#{page => L} || L <- pages(P, O)] ++
        [
            Base#{variant := V, writers => W, readers => R, operations := N}
         || {V, R} <- [{control, 0}, {live, 1}]
        ] ++
        [Base#{history => H} || H <- extra(P, history, O, [100000, 1000000])].

write(V, W, N) ->
    #{
        op => append,
        variant => V,
        writers => W,
        readers => 0,
        history => 0,
        streams => W,
        operations => N
    }.

pages(smoke, O) -> axis(page, O, [10]);
pages(_, O) -> axis(page, O, [10, 100, 1000]).
axis(Key, O, Default) ->
    case maps:find(Key, O) of
        error -> Default;
        {ok, V} -> [V]
    end.
extra(extended, Key, O, Values) when not is_map_key(Key, O) -> Values;
extra(_, _, _, _) -> [].

skip(#{history := 0, op := Op}) when Op =/= append -> needs_populated_history;
skip(#{scenario := global_replay, streams := S, writers := W, history := H}) when
    S < max(2, W); S > H
->
    requires_multiple_populated_streams_and_one_per_writer;
skip(#{backend := file, writers := W}) when W > 4 -> file_replacement_writer_limit_4;
skip(#{backend := file, payload := P}) when P > 1024 -> file_text_payload_limit_1024;
skip(#{backend := file, history := H, writers := W, operations := N, batch := B}) when
    H + W * N * B > 1000
->
    file_replacement_event_limit_1000;
skip(_) ->
    false.
