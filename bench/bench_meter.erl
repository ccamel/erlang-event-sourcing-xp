-module(bench_meter).
-moduledoc "Closed-loop workers. Only barrier and completion messages cross the coordinator.".
-export([run/2, time/2, more/2]).

%% Every participant completes at least one iteration. Background consumers
%% stop on their own budget too: an unbounded reader can starve the publisher.
more(_, 0) -> true;
more({count, N}, Done) -> Done < N;
more({until, Deadline}, _) -> erlang:monotonic_time(nanosecond) < Deadline;
more({publishing, Active, Budget}, K) -> more(Budget, K) andalso atomics:get(Active, 1) > 0.

run(Jobs, Budget) ->
    Owner = self(),
    Active = atomics:new(1, []),
    Writers = length([ok || {writer, _} <- Jobs]),
    atomics:put(Active, 1, Writers),
    Workers = [spawn_monitor(fun() -> worker(Owner, Role, Fun, Active) end) || {Role, Fun} <- Jobs],
    erlang:system_flag(scheduler_wall_time, true),
    try
        [
            receive
                {ready, Pid} -> ok;
                {'DOWN', Ref, _, Pid, _} -> error(worker_start)
            end
         || {Pid, Ref} <- Workers
        ],
        Before = sample(),
        Start = erlang:monotonic_time(nanosecond),
        Limit =
            case Budget of
                {milliseconds, Ms} -> {until, Start + Ms * 1000000};
                {count, _} -> Budget
            end,
        [Pid ! {go, Limit} || {Pid, _} <- Workers],
        Results = [
            receive
                {'DOWN', Ref, process, Pid, {complete, Result}} -> Result;
                {'DOWN', Ref, process, Pid, _} -> error(worker_exit)
            end
         || {Pid, Ref} <- Workers
        ],
        After = sample(),
        {summarize(Results, Start, resources(Before, After)), [D || #{data := D} <- Results]}
    after
        erlang:system_flag(scheduler_wall_time, false),
        [
            begin
                exit(P, kill),
                demonitor(R, [flush])
            end
         || {P, R} <- Workers
        ]
    end.

worker(Owner, Role, Fun, Active) ->
    put(samples, #{}),
    {reductions, R} = process_info(self(), reductions),
    Owner ! {ready, self()},
    receive
        {go, Budget} ->
            Limit =
                case Role of
                    background -> {publishing, Active, Budget};
                    _ -> Budget
                end,
            Begin = erlang:monotonic_time(nanosecond),
            Data =
                try
                    Fun(Limit)
                catch
                    Class:Reason:Stack -> #{failure => failure(Class, Reason, Stack)}
                end,
            End = erlang:monotonic_time(nanosecond),
            case Role of
                writer -> atomics:sub(Active, 1, 1);
                _ -> ok
            end,
            {reductions, Final} = process_info(self(), reductions),
            exit(
                {complete, #{
                    role => Role,
                    started => Begin,
                    finished => End,
                    reductions => Final - R,
                    samples => get(samples),
                    data => Data
                }}
            )
    end.

%% Do not serialize backend exceptions, envelopes or connection options.
failure(Class, Reason, [{M, F, _, Info} | _]) ->
    Tag =
        case Reason of
            A when is_atom(A) -> A;
            _ -> invalid_result
        end,
    #{
        class => Class,
        reason => Tag,
        module => M,
        function => F,
        line => proplists:get_value(line, Info, 0)
    }.

time(Operation, Fun) ->
    Start = erlang:monotonic_time(nanosecond),
    Result =
        try
            Fun()
        catch
            Class:Reason:Stack ->
                record({Operation, exception}, erlang:monotonic_time(nanosecond) - Start),
                erlang:raise(Class, Reason, Stack)
        end,
    Elapsed = erlang:monotonic_time(nanosecond) - Start,
    Outcome =
        case Result of
            {ok, _} -> success;
            {error, {wrong_expected_revision, _, _}} -> conflict;
            {error, command_already_committed} -> duplicate;
            {error, {outcome_unknown, _}} -> uncertain;
            _ -> error
        end,
    record({Operation, Outcome}, Elapsed),
    Result.

%% 32 buckets per octave, keeping exact endpoints. Never clip slow outliers.
record(Key, Ns) ->
    Shift = max(0, trunc(math:log2(max(1, Ns))) - 5),
    Bin = (((Ns bsr Shift) + 1) bsl Shift) - 1,
    All = get(samples),
    {Count, Min, Max, Bins} = maps:get(Key, All, {0, Ns, Ns, #{}}),
    Updated = Bins#{Bin => maps:get(Bin, Bins, 0) + 1},
    put(samples, All#{Key => {Count + 1, min(Ns, Min), max(Ns, Max), Updated}}).

summarize(Results, Start, VM) ->
    End = lists:max([T || #{finished := T} <- Results]),
    Elapsed = End - Start,
    Samples = lists:foldl(
        fun(#{samples := S}, Acc) ->
            maps:merge_with(fun merge/3, Acc, S)
        end,
        #{},
        Results
    ),
    Workers = [
        #{
            role => R,
            start_ns => A - Start,
            end_ns => B - Start,
            reductions => N,
            counts => [
                #{operation => Op, outcome => O, n => C}
             || {{Op, O}, {C, _, _, _}} <- maps:to_list(S)
            ]
        }
     || #{role := R, started := A, finished := B, reductions := N, samples := S} <- Results
    ],
    #{
        elapsed_ns => Elapsed,
        vm => VM,
        workers => Workers,
        failures => [F || #{data := #{failure := F}} <- Results],
        latency => [distribution(Key, Hist) || {Key, Hist} <- maps:to_list(Samples)]
    }.

merge(_, {C, L, H, B}, {D, M, I, A}) ->
    {C + D, min(L, M), max(H, I), maps:merge_with(fun(_, X, Y) -> X + Y end, B, A)}.

distribution({Op, Outcome}, {N, Min, Max, Bins}) ->
    Ordered = lists:sort(maps:to_list(Bins)),
    P = fun(Percent) -> min(Max, rank((N * Percent + 99) div 100, Ordered)) end,
    #{
        operation => Op,
        outcome => Outcome,
        n => N,
        min_ns => Min,
        median_ns => P(50),
        p95_ns => P(95),
        p99_ns => P(99),
        max_ns => Max,
        bins_ns => [[U, C] || {U, C} <- Ordered]
    }.

rank(K, [{U, C} | _]) when K =< C -> U;
rank(K, [{_, C} | Bins]) -> rank(K - C, Bins).

sample() ->
    Memory = erlang:memory(total),
    {R, _} = statistics(reductions),
    {G, Words, _} = statistics(garbage_collection),
    {Memory, R, G, Words, scheduler:get_sample()}.

resources({M0, R0, G0, W0, S0}, {M, R, G, W, S}) ->
    {total, Busy, _} = lists:keyfind(total, 1, scheduler:utilization(S0, S)),
    #{
        memory_before_bytes => M0,
        memory_after_bytes => M,
        reductions => R - R0,
        collections => G - G0,
        reclaimed_words => W - W0,
        scheduler_utilization => Busy
    }.
