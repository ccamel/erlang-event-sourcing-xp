-module(bench_work).
-moduledoc "One independent repetition through the public store API, including its own disposable warm-up.".
-export([run/1]).

run(#{warmup_ms := Ms, operations := N} = C) ->
    case Ms of
        0 ->
            execute(C, {count, N});
        _ ->
            Warm = C#{history := min(100, maps:get(history, C))},
            case execute(Warm, {milliseconds, Ms}) of
                #{status := ok} -> execute(C, {count, N});
                Failure -> Failure#{phase => warmup}
            end
    end.

execute(#{backend := Backend} = C, Limit) ->
    bench_store:with(Backend, fun(M) ->
        F = bench_history:prepare(M, C),
        Jobs = jobs(M, F, C),
        {Stats, Results} = bench_meter:run(Jobs, Limit),
        Report = rates(Stats, C, Results),
        try
            Verified = bench_history:verify(M, F, Results),
            check_observations(Verified, Results),
            Status =
                case maps:get(failures, Stats) of
                    [] -> ok;
                    _ -> failed
                end,
            Report#{status => Status, verified => Verified}
        catch
            _:_:Stack ->
                [{Module, Function, _, Info} | _] = Stack,
                Report#{
                    status => failed,
                    verification_error => #{
                        module => Module,
                        function => Function,
                        line => proplists:get_value(line, Info, 0)
                    }
                }
        end
    end).

jobs(M, F, #{writers := W, readers := R} = C) ->
    Writers = [{writer, writer(M, F, C, I)} || I <- lists:seq(1, W)],
    case R of
        0 ->
            Writers;
        _ ->
            Role =
                case W of
                    0 -> reader;
                    _ -> background
                end,
            Read = reader(M, F, C),
            Writers ++ [{Role, Read(I)} || I <- lists:seq(1, R)]
    end.

writer(M, F, #{variant := V, batch := N}, I) ->
    S =
        case V of
            contended -> 1;
            independent -> I + 1;
            _ -> I
        end,
    R = bench_history:revision(F, S),
    Op =
        case V of
            lookup_append -> lookup_append;
            _ -> append
        end,
    fun(Limit) ->
        Write = fun(K, #{revision := Rev, wins := Wins, losses := Losses} = Acc) ->
            Id = <<I:64, K:64>>,
            B = {S, Rev, Id, N},
            Batch = bench_history:batch(F, B),
            Stream = bench_history:stream(S),
            New = Rev + N,
            case bench_meter:time(Op, fun() -> publish(Op, M, Stream, Rev, Id, Batch) end) of
                {ok, New} ->
                    Acc#{revision := New, wins := [B | Wins]};
                {error, {wrong_expected_revision, Rev, Actual}} when
                    V =:= contended,
                    is_integer(Actual),
                    Actual > Rev,
                    (Actual - Rev) rem N =:= 0
                ->
                    Acc#{revision := Actual, losses := [{S, Id, Actual} | Losses]};
                _ ->
                    error(publication_failed)
            end
        end,
        repeat(Limit, Write, 0, #{revision => R, wins => [], losses => []})
    end.

publish(lookup_append, M, S, R, Id, Batch) ->
    case M:command_committed(S, Id) of
        {ok, false} -> M:append(S, R, Batch);
        {ok, true} -> {error, unexpected_membership};
        Error -> Error
    end;
publish(append, M, S, R, _, Batch) ->
    M:append(S, R, Batch).

repeat(Limit, Fun, K, Acc) ->
    case bench_meter:more(Limit, K) of
        true -> repeat(Limit, Fun, K + 1, Fun(K + 1, Acc));
        false -> Acc
    end.

reader(M, #{initial := Bs}, #{op := membership, variant := V, seed := Seed}) ->
    Ids = list_to_tuple([C || {1, _, C, _} <- Bs]),
    Size = tuple_size(Ids),
    Stream = bench_history:stream(
        case V of
            other_stream -> 2;
            _ -> 1
        end
    ),
    Expected = V =/= unknown andalso V =/= other_stream,
    fun(I) ->
        fun(Limit) ->
            rand:seed(exsss, Seed + I),
            repeat(
                Limit,
                fun(K, Acc) ->
                    Id =
                        case V of
                            first -> element(1, Ids);
                            last -> element(Size, Ids);
                            unknown -> <<I:64, K:64>>;
                            _ -> element(rand:uniform(Size), Ids)
                        end,
                    {ok, Expected} = bench_meter:time(membership, fun() ->
                        M:command_committed(Stream, Id)
                    end),
                    Acc
                end,
                0,
                #{}
            )
        end
    end;
reader(M, F, #{op := Op, variant := V, batch := N}) when Op =:= head; Op =:= global_head ->
    S = bench_history:stream(1),
    {Key, Initial, Read} =
        case Op of
            head -> {stream_head, bench_history:revision(F, 1), fun() -> M:head(S) end};
            global_head -> {final_position, maps:get(horizon, F), fun M:global_head/0}
        end,
    fun(_) ->
        fun(Limit) ->
            Last = repeat(
                Limit,
                fun(_, Prev) ->
                    {ok, H} = bench_meter:time(Op, Read),
                    true = is_integer(H) andalso H >= Prev,
                    true = Op =:= global_head orelse (H - Initial) rem N =:= 0,
                    true = V =/= idle orelse H =:= Initial,
                    H
                end,
                0,
                Initial
            ),
            #{observed => Key, last => Last}
        end
    end;
reader(M, F, C) ->
    Replay = bench_replay:prepare(M, F, C),
    fun(_) ->
        fun(Limit) ->
            repeat(
                Limit,
                fun(_, Total) ->
                    {ok, Count} = bench_meter:time(replay, Replay),
                    Total#{read := maps:get(read, Total) + Count}
                end,
                0,
                #{read => 0}
            )
        end
    end.

check_observations(Verified, Results) ->
    [true = Last =< maps:get(Key, Verified) || #{observed := Key, last := Last} <- Results].

rates(
    #{latency := Latency, workers := Workers} = Stats, #{batch := N}, Results
) ->
    WriteEnd = lists:max([0 | [T || #{role := writer, end_ns := T} <- Workers]]),
    ReadEnd = lists:max([0 | [T || #{role := R, end_ns := T} <- Workers, R =/= writer]]),
    FirstWriter = lists:min([WriteEnd | [T || #{role := writer, start_ns := T} <- Workers]]),
    FirstReader = lists:min([ReadEnd | [T || #{role := R, start_ns := T} <- Workers, R =/= writer]]),
    Overlap = max(0, min(ReadEnd, WriteEnd) - max(FirstWriter, FirstReader)),
    Read = lists:sum([K || #{read := K} <- Results]),
    Groups = maps:groups_from_list(fun(#{operation := Op}) -> Op end, Latency),
    Rates = maps:map(
        fun(Op, Histograms) ->
            IsWrite = Op =:= append orelse Op =:= lookup_append,
            Duration =
                case IsWrite of
                    true -> WriteEnd;
                    false -> ReadEnd
                end,
            Hz = 1.0e9 / max(1, Duration),
            Counts = maps:from_list([{Outcome, K} || #{outcome := Outcome, n := K} <- Histograms]),
            Attempts = lists:sum(maps:values(Counts)),
            Good = maps:get(success, Counts, 0),
            Counts#{
                attempts => Attempts,
                successful => Good,
                attempts_s => Attempts * Hz,
                successful_s => Good * Hz,
                published_events_s =>
                    case IsWrite of
                        true -> Good * N * Hz;
                        false -> 0
                    end,
                conflicts => maps:get(conflict, Counts, 0),
                duplicates => maps:get(duplicate, Counts, 0),
                uncertain => maps:get(uncertain, Counts, 0),
                errors => maps:get(error, Counts, 0) + maps:get(exception, Counts, 0)
            }
        end,
        Groups
    ),
    Stats#{
        write_elapsed_ns => WriteEnd,
        read_elapsed_ns => ReadEnd,
        overlap_ns => Overlap,
        rates => Rates,
        read_events => Read,
        read_events_s => Read * 1.0e9 / max(1, ReadEnd)
    }.
