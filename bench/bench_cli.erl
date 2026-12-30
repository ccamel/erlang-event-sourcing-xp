-module(bench_cli).
-moduledoc "Standalone entry point; never run the host application or load its sys.config.".
-export([main/0]).

main() ->
    logger:set_primary_config(level, critical),
    case init:get_plain_arguments() of
        ["list"] ->
            bench_plan:list(),
            halt();
        [B, S, P] ->
            try bench_plan:parse(B, S, P) of
                {Backends, Scenarios, Profile, Options} ->
                    Env = bench_report:environment(),
                    Results = lists:append([
                        run(Store, Scenarios, Profile, Options)
                     || Store <- Backends
                    ]),
                    bench_report:save(#{environment => Env, overrides => Options, cases => Results}),
                    case
                        lists:any(
                            fun(#{status := Status}) ->
                                Status =:= failed orelse Status =:= unavailable
                            end,
                            Results
                        )
                    of
                        true -> halt(1);
                        false -> halt()
                    end
            catch
                throw:{invalid, Key, Value} ->
                    io:format(standard_error, "Invalid ~s: ~ts. See just bench-list.~n", [
                        Key, Value
                    ]),
                    halt(2)
            end
    end.

run(Store, Scenarios, Profile, Options) ->
    io:format("~n~s / ~s~n", [Store, Profile]),
    Plan = bench_plan:cases(Store, Scenarios, Profile, Options),
    {Results, _} = lists:mapfoldl(fun experiment/2, false, Plan),
    Cases = bench_report:scaling(Results),
    bench_report:print(Cases),
    Cases.

experiment(C, Unavailable) ->
    case bench_plan:skip(C) of
        false when Unavailable =/= false ->
            {#{config => C, status => skipped, reason => Unavailable}, Unavailable};
        false ->
            Trials = repeat(C, maps:get(repetitions, C), []),
            Case = #{config => C, trials => Trials},
            case lists:last(Trials) of
                #{status := ok} ->
                    {Case#{status => ok, summary => bench_report:summarize(Trials)}, false};
                #{status := unavailable, reason := Why} ->
                    {Case#{status => unavailable, reason => Why}, Why};
                Bad ->
                    {
                        Case#{
                            status => failed,
                            reason => maps:with([phase, failures, verification_error, reason], Bad)
                        },
                        false
                    }
            end;
        Why ->
            {#{config => C, status => skipped, reason => Why}, Unavailable}
    end.

repeat(_, 0, Acc) ->
    lists:reverse(Acc);
repeat(C, N, Acc) ->
    Trial =
        try
            bench_work:run(C)
        catch
            throw:{unavailable, Reason} ->
                #{status => unavailable, reason => Reason};
            Class:_:Stack ->
                [{M, F, _, Info} | _] = Stack,
                #{
                    status => failed,
                    reason => #{
                        class => Class,
                        module => M,
                        function => F,
                        line => proplists:get_value(line, Info, 0)
                    }
                }
        end,
    case Trial of
        #{status := ok} -> repeat(C, N - 1, [Trial | Acc]);
        _ -> lists:reverse([Trial | Acc])
    end.
