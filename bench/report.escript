#!/usr/bin/env escript
%%! -noshell
-mode(compile).

main([Source]) ->
    try
        Files = sources(Source),
        Reports = [report(Path) || Path <- Files],
        BenchDir = filename:dirname(escript:script_name()),
        {ok, Instructions} = file:read_file(filename:join(BenchDir, "report-prompt.txt")),
        {ok, Protocol} = file:read_file(filename:join(BenchDir, "README.md")),
        Evidence = iolist_to_binary(json:encode(Reports)),
        Prompt = [Instructions, <<"\nBenchmark protocol:\n">>, Protocol,
                  <<"\nSelected benchmark data (JSON):\n">>, Evidence, <<"\n">>],
        Copilot = case os:find_executable("copilot") of
            false -> throw({report, "Copilot CLI not found in PATH"});
            Path -> Path
        end,
        Destination = "bench/BASELINE.md",
        Before = case file:read_file(Destination) of
            {ok, _} = Existing -> Existing;
            {error, enoent} = Missing -> Missing;
            {error, _} -> throw({report, "Cannot read destination; no agent was started"})
        end,
        io:format("Selected reports (~B bytes of extracted data; ~B bytes with protocol and prompt):~n", [
            byte_size(Evidence), iolist_size(Prompt)
        ]),
        [io:format("  ~ts~n", [Path]) || Path <- Files],
        io:format("Copilot will receive these results and may incur token charges. "
                  "A successful response will replace ~ts.~n", [Destination]),
        case io:get_line("Proceed? [y/N] ") of
            eof -> throw({report, "No confirmation; no agent was started"});
            {error, _} -> throw({report, "Cannot read confirmation; no agent was started"});
            Answer ->
                case string:lowercase(string:trim(Answer)) of
                    "y" -> generate(Copilot, Prompt, Reports, Destination, Before);
                    _ -> throw({report, "Cancelled; no agent was started"})
                end
        end
    catch
        throw:{report, Message} -> io:format(standard_error, "bench-report: ~ts~n", [Message]), halt(1);
        error:Reason:Stack ->
            [{Module, Function, _, Info} | _] = Stack,
            io:format(standard_error, "bench-report: ~tp (~p:~p:~p)~n", [
                Reason, Module, Function, proplists:get_value(line, Info, 0)
            ]),
            halt(1)
    end;
main(_) ->
    io:format(standard_error, "Usage: just bench-report <report.json|report.json.gz|directory>~n", []),
    halt(2).

sources(Source) ->
    case filelib:is_dir(Source) of
        true ->
            {ok, Names} = file:list_dir(Source),
            Paths = [filename:join(Source, N) || N <- lists:sort(Names), supported(N)],
            case Paths of [] -> throw({report, "No .json or .json.gz reports in directory"}); _ -> Paths end;
        false ->
            case supported(Source) of
                true -> [Source];
                false -> throw({report, "Expected a .json file, .json.gz file, or directory"})
            end
    end.

supported(Name) -> lists:suffix(".json", Name) orelse lists:suffix(".json.gz", Name).

report(Path) ->
    Raw = case file:read_file(Path) of
        {ok, B} -> B;
        {error, _} -> throw({report, ["Cannot read report: ", Path]})
    end,
    Decoded = try
        Data = case lists:suffix(".gz", Path) of true -> zlib:gunzip(Raw); false -> Raw end,
        json:decode(Data)
    catch _:_ -> throw({report, ["Invalid JSON or gzip report: ", Path]}) end,
    try
        #{<<"environment">> := Env, <<"overrides">> := Overrides, <<"cases">> := Cases} = Decoded,
        true = is_map(Env) andalso is_map(Overrides) andalso is_list(Cases) andalso Cases =/= [],
        [true = maps:is_key(K, Env) || K <- [<<"timestamp">>, <<"git_sha">>, <<"dirty">>,
            <<"os">>, <<"architecture">>, <<"otp">>, <<"erts">>]],
        [true = is_binary(maps:get(K, Env)) || K <- [<<"timestamp">>, <<"git_sha">>]],
        #{source => unicode:characters_to_binary(Path),
          sha256 => binary:encode_hex(crypto:hash(sha256, Raw), lowercase),
          environment => Env, overrides => Overrides, cases => [case_data(C) || C <- Cases]}
    catch _:_ -> throw({report, ["Invalid benchmark report structure: ", Path]}) end.

case_data(#{<<"config">> := Config, <<"status">> := Status} = Case) when is_map(Config) ->
    true = lists:member(Status, [<<"ok">>, <<"skipped">>, <<"unavailable">>, <<"failed">>]),
    [true = maps:is_key(K, Config) || K <- [<<"backend">>, <<"scenario">>, <<"profile">>,
        <<"op">>, <<"variant">>, <<"history">>, <<"payload">>, <<"streams">>, <<"batch">>,
        <<"page">>, <<"seed">>, <<"writers">>, <<"readers">>, <<"warmup_ms">>,
        <<"repetitions">>, <<"operations">>]],
    Trials = maps:get(<<"trials">>, Case, []),
    true = is_list(Trials),
    case Status of
        <<"ok">> ->
            true = length(Trials) =:= maps:get(<<"repetitions">>, Config),
            true = Trials =/= [],
            Summary = maps:get(<<"summary">>, Case),
            true = is_map(Summary) andalso map_size(Summary) > 0,
            [begin
                true = is_map(Stats),
                [true = is_number(maps:get(K, Stats)) || K <- [<<"successful_s">>, <<"min_s">>,
                    <<"max_s">>, <<"events_s">>, <<"attempts_s">>, <<"conflicts">>]]
             end || Stats <- maps:values(Summary)],
            [validate_trial(T, maps:keys(Summary)) || T <- Trials];
        _ -> ok
    end,
    Keep = maps:with([<<"config">>, <<"status">>, <<"reason">>, <<"summary">>, <<"scaling">>], Case),
    Keep#{<<"trials">> => [trial_data(T) || T <- Trials]}.

validate_trial(T, Operations) ->
    true = maps:get(<<"status">>, T) =:= <<"ok">>,
    true = is_map(maps:get(<<"verified">>, T)) andalso maps:get(<<"failures">>, T) =:= [],
    Rates = maps:get(<<"rates">>, T),
    true = is_map(Rates) andalso lists:sort(maps:keys(Rates)) =:= lists:sort(Operations),
    [begin
        true = is_map(Rate),
        [true = is_number(maps:get(K, Rate)) || K <- [<<"attempts">>, <<"successful">>,
            <<"successful_s">>, <<"conflicts">>, <<"duplicates">>, <<"uncertain">>, <<"errors">>]]
     end || Rate <- maps:values(Rates)],
    Latency = maps:get(<<"latency">>, T),
    true = is_list(Latency) andalso Latency =/= [],
    [begin
        true = lists:member(maps:get(<<"operation">>, H), Operations),
        true = is_binary(maps:get(<<"outcome">>, H)),
        [true = is_number(maps:get(K, H)) || K <- [<<"n">>, <<"min_ns">>, <<"median_ns">>,
            <<"p95_ns">>, <<"p99_ns">>, <<"max_ns">>]]
     end || H <- Latency],
    ok.

trial_data(T) when is_map(T) ->
    Kept = maps:with([<<"status">>, <<"backend_info">>, <<"verified">>, <<"failures">>,
        <<"verification_error">>, <<"reason">>, <<"phase">>, <<"vm">>, <<"elapsed_ns">>,
        <<"write_elapsed_ns">>, <<"read_elapsed_ns">>, <<"overlap_ns">>,
        <<"read_events">>, <<"read_events_s">>], T),
    Rates = maps:map(fun(_, Rate) -> maps:with([<<"attempts">>, <<"successful">>, <<"conflicts">>,
        <<"duplicates">>, <<"uncertain">>, <<"errors">>, <<"successful_s">>], Rate) end,
        maps:get(<<"rates">>, T, #{})),
    Histograms = [maps:without([<<"bins_ns">>], H) || H <- maps:get(<<"latency">>, T, [])],
    Kept#{<<"latency">> => Histograms, <<"rates">> => Rates}.

generate(Copilot, Prompt, Reports, Destination, Before) ->
    Temp = temp_dir(),
    try
        PromptPath = filename:join(Temp, "prompt"),
        AnswerPath = filename:join(Temp, "answer"),
        ok = file:write_file(PromptPath, Prompt, [exclusive]),
        Command = "exec \"$1\" --silent --no-ask-user --no-auto-update --no-custom-instructions "
                  "--disable-builtin-mcps --available-tools=none < \"$2\" > \"$3\"",
        Port = open_port({spawn_executable, "/bin/sh"}, [binary, exit_status, stderr_to_stdout,
            {args, ["-c", Command, "bench-report", Copilot, PromptPath, AnswerPath]},
            {env, [{"COPILOT_ALLOW_ALL", false}, {"COPILOT_CUSTOM_INSTRUCTIONS_DIRS", false}]}]),
        case wait(Port) of
            0 -> ok;
            Exit -> throw({report, io_lib:format("Copilot exited with status ~B; report unchanged", [Exit])})
        end,
        {ok, Answer} = file:read_file(AnswerPath),
        validate_answer(Answer),
        Content = ["# Event Store baseline\n\n", source_manifest(Reports), Answer, "\n"],
        NewPath = filename:join(Temp, "BASELINE.md"),
        ok = file:write_file(NewPath, Content, [exclusive]),
        case file:read_file(Destination) of
            Before -> ok;
            _ -> throw({report, "Destination changed during generation; report not replaced"})
        end,
        ok = file:rename(NewPath, Destination),
        io:format("Report written to ~ts; review the interpretation and numbers before committing.~n", [Destination])
    after
        ok = file:del_dir_r(Temp)
    end.

temp_dir() ->
    Name = "bench/.report-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12), lowercase)),
    ok = file:make_dir(Name),
    ok = file:change_mode(Name, 8#700),
    Name.

wait(Port) ->
    receive
        {Port, {data, Data}} -> io:put_chars(standard_error, Data), wait(Port);
        {Port, {exit_status, Status}} -> Status
    end.

validate_answer(Answer) ->
    case unicode:characters_to_binary(Answer, utf8, utf8) of
        Binary when is_binary(Binary) ->
            Clean = string:trim(Binary),
            case Clean of
                <<"## Observations", _/binary>> -> ok;
                _ -> throw({report, "Copilot returned an invalid response; report unchanged"})
            end,
            [case binary:match(Clean, Heading) of
                 nomatch -> throw({report, "Copilot response is incomplete; report unchanged"});
                 _ -> ok
             end || Heading <- [<<"## Interpretation and limitations">>, <<"## Open questions">>]],
            ok;
        _ -> throw({report, "Copilot returned invalid UTF-8; report unchanged"})
    end.

source_manifest(Reports) ->
    ["## Sources\n\nThe following reports are the source of truth. SHA-256 covers each "
     "selected file as stored, including compression. Review the AI-generated analysis "
     "against these reports.\n\n",
     [["- `", markdown_path(maps:get(source, R)), <<"` — SHA-256 `"/utf8>>, maps:get(sha256, R),
       "`; commit `", maps:get(<<"git_sha">>, maps:get(environment, R)), "`; timestamp `",
       maps:get(<<"timestamp">>, maps:get(environment, R)), "`.\n"] || R <- Reports],
     "\n## Coverage\n\n", [coverage(R) || R <- Reports], "\n"].

coverage(#{source := Source, cases := Cases}) ->
    Counts = [length([ok || #{<<"status">> := S} <- Cases, S =:= Status])
              || Status <- [<<"ok">>, <<"skipped">>, <<"unavailable">>, <<"failed">>]],
    Problems = [C || #{<<"status">> := Status} = C <- Cases, Status =/= <<"ok">>],
    Backends = [<<"ets">>, <<"file">>, <<"mnesia">>, <<"postgres">>],
    Scenarios = [<<"append">>, <<"concurrent_append">>, <<"contended_append">>,
                 <<"membership">>, <<"horizons">>, <<"replay">>, <<"global_replay">>],
    Missing = [begin
        Present = [S || #{<<"config">> := #{<<"backend">> := B, <<"scenario">> := S}} <- Cases,
                        B =:= Backend],
        {Backend, [S || S <- Scenarios, not lists:member(S, Present)]}
    end || Backend <- Backends],
    [unicode:characters_to_binary(io_lib:format(
        "### `~ts`~n~n- Cases: ~B successful, ~B skipped, ~B unavailable, ~B failed.~n",
        [markdown_path(Source) | Counts])),
     [["- ", maps:get(<<"status">>, C), ": `", json:encode(maps:get(<<"config">>, C)),
       "`; reason: `", json:encode(maps:get(<<"reason">>, C, null)), "`.\n"] || C <- Problems],
     [["- No cases selected for ", B, ": ", lists:join(", ", Absent), ".\n"]
      || {B, Absent} <- Missing, Absent =/= []], "\n"].

markdown_path(Path) ->
    binary:replace(binary:replace(Path, <<"`">>, <<"'">>, [global]), <<"\n">>, <<" ">>, [global]).
