-module(es_event_store_cases).
-moduledoc """
Run each case on a fresh journal. Drivers supply physical failure boundaries,
corruption, a gap between two published positions and reopen, not oracles.
The observer is independent of the writers and uses only the public API.
""".

-include_lib("eunit/include/eunit.hrl").
-export([test_cases/1]).

-define(ALL, {0, infinity}).
-define(A, <<0, 255, 1:112>>).
-define(B, <<2:128>>).

test_cases(#{module := Store} = Driver) ->
    [
        {"validation, membership and revision precedence", fun() -> batches(Store) end},
        {"same revision, distinct commands", fun() -> race(Store, ?B) end},
        {"same revision and command", fun() -> race(Store, ?A) end},
        {"exact pages across gaps and a frozen horizon", fun() -> pages(Driver) end},
        {"range and limit validation", fun() -> bounds(Store) end},
        {"term and key equality across reopen", fun() -> round_trip(Driver) end},
        {"unreadable events are not absent", fun() -> corruption(Driver) end},
        {"confirmed failure reserves nothing", fun() -> failure(Driver) end}
    ] ++
        [
            {"writer death: " ++ atom_to_list(Point), fun() -> recovery(Driver, Point) end}
         || Point <- [before_publish, publishing, before_reply]
        ].

stream() -> {event_case, {erlang:system_time(), erlang:unique_integer([positive])}}.

batch(S, Id, First, Last) ->
    Data = #{1 => integer, 1.0 => float, <<0, 255>> => {1 bsl 90, [a | b]}},
    Command = es_contract_command_envelope:new(S, es_contract_command:new(import, 1, #{}), #{
        id => Id, metadata => #{<<"source">> => Data, tags => [<<0, 255>>]}
    }),
    [
        es_contract_event_envelope:new(Command, I, 7, es_contract_event:new(stored, I, Data))
     || I <- lists:seq(First, Last)
    ].

batches(Store) ->
    S = stream(),
    Other = stream(),
    [One, Two] = Batch = batch(S, ?A, 1, 2),
    assert_journal(Store, S, [], [?A, ?B]),
    ?assertEqual({ok, 0}, Store:append(S, 0, [])),
    ?assertEqual({error, {wrong_expected_revision, 1, 0}}, Store:append(S, 1, [])),
    ?assertEqual({ok, false}, Store:command_committed(S, ?A)),
    ?assertEqual({ok, 2}, Store:append(S, 0, Batch)),
    [Mixed] = batch(S, ?B, 2, 2),
    lists:foreach(
        fun({R, Events}) ->
            ?assertMatch({error, {invalid_batch, _}}, Store:append(S, R, Events))
        end,
        [
            {-1, []},
            {0.0, Batch},
            {0, [One, Mixed]},
            {0, [Two]},
            {0, [One, One]},
            {0, [One, #{}]},
            {0, [One | bad_tail]},
            {0, [maps:remove(data, One)]},
            {0, batch(Other, ?A, 1, 1)},
            {0, [One | batch(S, ?A, 3, 3)]}
        ]
    ),
    lists:foreach(
        fun(R) ->
            ?assertEqual(
                {error, command_already_committed}, Store:append(S, R, batch(S, ?A, R + 1, R + 1))
            )
        end,
        [0, 2]
    ),
    ?assertEqual({error, {wrong_expected_revision, 0, 2}}, Store:append(S, 0, [])),
    ?assertEqual({ok, 2}, Store:append(S, 2, [])),
    assert_journal(Store, S, Batch, [?A, ?B]),
    ?assertEqual({ok, false}, Store:command_committed(Other, ?A)),
    Next = batch(Other, ?A, 1, 1),
    ?assertEqual({ok, 1}, Store:append(Other, 0, Next)),
    assert_journal(Store, Other, Batch ++ Next, [?A]).

%% Only two sequential histories are possible. Pick the winner by its reply,
%% then use that same whole batch for every view, including the loser's key.
race(Store, Id) ->
    S = stream(),
    Parent = self(),
    Writers = [
        begin
            Batch = batch(S, C, 1, 2),
            {Pid, Ref} = spawn_monitor(fun() ->
                {ok, false} = Store:command_committed(S, C),
                Parent ! {ready, self()},
                receive
                    go -> Parent ! {result, self(), Store:append(S, 0, Batch)}
                end
            end),
            {Pid, Ref, Batch}
        end
     || C <- [?A, Id]
    ],
    [
        receive
            {ready, Pid} -> ok
        end
     || {Pid, _, _} <- Writers
    ],
    [Pid ! go || {Pid, _, _} <- Writers],
    Results = [
        receive
            {result, Pid, Result} ->
                receive
                    {'DOWN', Ref, process, Pid, normal} -> {Result, Batch}
                end;
            {'DOWN', Ref, process, Pid, Reason} ->
                error(Reason)
        end
     || {Pid, Ref, Batch} <- Writers
    ],
    Loser =
        case Id of
            ?A -> command_already_committed;
            _ -> {wrong_expected_revision, 0, 2}
        end,
    ?assertEqual(lists:sort([{ok, 2}, {error, Loser}]), lists:sort([R || {R, _} <- Results])),
    [Winner] = [Batch || {{ok, 2}, Batch} <- Results],
    assert_journal(Store, S, Winner, [?A, Id]).

pages(#{module := Store, gap := Gap}) ->
    S = stream(),
    Other = stream(),
    [One, Two] = First = batch(S, ?A, 1, 2),
    {ok, 2} = Store:append(S, 0, First),
    Gap(),
    [Three, Four] = Next = batch(S, ?B, 3, 4),
    {ok, 4} = Store:append(S, 2, Next),
    {ok, H} = Store:global_head(),
    {ok, [{P, One}, {Q, Two}, {R, Three}, {H, Four}] = Log} = Store:read_all(?ALL, 10),
    ?assert(P < Q andalso Q < R andalso R < H),
    %% A backend may allocate contiguous positions inside one transaction.
    [{Left, {Right, _} = Following} | _] = [
        {A, B}
     || {A, {NextPos, _} = B} <- [{P, {Q, Two}}, {Q, {R, Three}}], A + 1 < NextPos
    ],
    ?assertEqual({ok, []}, Store:read_all({Left + 1, Right}, 3)),
    ?assertEqual({ok, [Following]}, Store:read_all({Left + 1, Right + 1}, 2)),
    lists:foreach(
        fun(Limit) ->
            ?assertEqual(
                {ok, lists:sublist([Two, Three], Limit)}, Store:read_stream(S, {2, 4}, Limit)
            ),
            ?assertEqual({ok, lists:sublist(Log, Limit)}, Store:read_all({0, H + 1}, Limit)),
            ?assertEqual(Log, scan(Store, Other, {0, H + 1}, Limit))
        end,
        [1, 2, 3, 4, 10]
    ),
    {ok, Latest} = Store:global_head(),
    ?assert(Latest > H).

%% Commit on another stream between *every* pair of pages.
scan(Store, Other, {From, To}, Limit) ->
    case Store:read_all({From, To}, Limit) of
        {ok, []} ->
            [];
        {ok, Page} ->
            {Pos, _} = lists:last(Page),
            {ok, Revision} = Store:head(Other),
            N = Revision + 1,
            {ok, N} = Store:append(Other, Revision, batch(Other, <<N:128>>, N, N)),
            Page ++ scan(Store, Other, {Pos + 1, To}, Limit)
    end.

bounds(Store) ->
    S = stream(),
    {ok, 2} = Store:append(S, 0, batch(S, ?A, 1, 2)),
    lists:foreach(
        fun(Read) ->
            [?assertEqual({ok, []}, Read(R, 1)) || R <- [{0, 0}, {1, 1}, {1 bsl 70, infinity}]],
            [
                ?assertMatch({error, {invalid_range, _}}, Read(R, 1))
             || R <- [
                    bad, {0}, {-1, 1}, {2, 1}, {1, -1}, {1, 1.0}, {0, unknown}, {infinity, infinity}
                ]
            ],
            [
                ?assertMatch({error, {invalid_limit, _}}, Read(?ALL, L))
             || L <- [-1, 0, 1.0, infinity]
            ]
        end,
        [fun Store:read_all/2, fun(R, L) -> Store:read_stream(S, R, L) end]
    ).

round_trip(#{module := Store, reopen := Reopen}) ->
    {Type, Unique} = stream(),
    Pairs = [{I, {key, I}} || I <- lists:seq(1, 80)],
    Map = maps:from_list(Pairs),
    Equal = maps:from_list(lists:reverse(Pairs)),
    Keys = [1, 1.0, #{n => 1}, #{n => 1.0}, <<0, 255>>, '_', '$1', Map],
    Entries = [
        begin
            S = {Type, {Unique, K}},
            Batch = batch(S, ?A, 1, 2),
            ?assertEqual({ok, false}, Store:command_committed(S, ?A)),
            ?assertEqual({ok, 2}, Store:append(S, 0, Batch)),
            {S, Batch}
        end
     || K <- Keys
    ],
    ok = Reopen(),
    lists:foreach(
        fun({S, Batch}) ->
            ?assertEqual({ok, Batch}, Store:read_stream(S, ?ALL, 3)),
            ?assertEqual({ok, true}, Store:command_committed(S, ?A))
        end,
        Entries
    ),
    Alias = {Type, {Unique, Equal}},
    ?assertEqual({ok, 2}, Store:head(Alias)),
    ?assertEqual(
        {error, command_already_committed}, Store:append(Alias, 2, batch(Alias, ?A, 3, 3))
    ),
    assert_journal(Store, Alias, lists:append([B || {_, B} <- Entries]), [?A]).

corruption(#{module := Store, corrupt := Corrupt}) ->
    S = stream(),
    {ok, 2} = Store:append(S, 0, batch(S, ?A, 1, 2)),
    Corrupt(S, 2),
    ?assertMatch({error, {corrupted_event, _}}, Store:read_stream(S, ?ALL, 10)),
    ?assertMatch({error, {corrupted_event, _}}, Store:read_all(?ALL, 10)).

failure(#{module := Store, fail := Fail}) ->
    S = stream(),
    Batch = batch(S, ?A, 1, 2),
    ?assertMatch({error, {storage_failure, _}}, Fail(fun() -> Store:append(S, 0, Batch) end)),
    assert_journal(Store, S, [], [?A]),
    ?assertEqual({ok, 2}, Store:append(S, 0, Batch)),
    assert_journal(Store, S, Batch, [?A]).

recovery(#{module := Store, interrupt := Interrupt}, Point) ->
    S = stream(),
    Other = stream(),
    N =
        case Point of
            publishing -> 8192;
            _ -> 2
        end,
    Batch = batch(S, ?A, 1, N),
    assert_journal(Store, S, [], [?A]),
    Release = Interrupt(Point, fun() -> Store:append(S, 0, Batch) end),
    %% DOWN precedes this head. Fix the one admissible history *before*
    %% releasing any abandoned work; no later observation can change it.
    {ok, H} = Store:head(S),
    ok = Release(),
    Published =
        case {Point, H} of
            {before_publish, 0} -> [];
            {publishing, 0} -> [];
            {publishing, N} -> Batch;
            {before_reply, N} -> Batch
        end,
    assert_journal(Store, S, Published, [?A]),
    Next = batch(Other, ?B, 1, 1),
    {ok, 1} = Store:append(Other, 0, Next),
    assert_journal(Store, S, Published ++ Next, [?A]),
    Retry = Store:append(S, 0, Batch),
    Final =
        case Published of
            [] ->
                ?assertEqual({ok, N}, Retry),
                Next ++ Batch;
            Batch ->
                ?assertEqual({error, command_already_committed}, Retry),
                Batch ++ Next
        end,
    assert_journal(Store, S, Final, [?A]).

assert_journal(Store, Stream, Journal, Ids) ->
    Events = [E || #{headers := #{stream_id := S}} = E <- Journal, S =:= Stream],
    Commands = [C || #{headers := #{command_id := C}} <- Events],
    ?assertEqual({ok, length(Events)}, Store:head(Stream)),
    ?assertEqual({ok, Events}, Store:read_stream(Stream, ?ALL, length(Events) + 1)),
    [
        ?assertEqual({ok, lists:member(Id, Commands)}, Store:command_committed(Stream, Id))
     || Id <- Ids
    ],
    {ok, Log} = Store:read_all(?ALL, length(Journal) + 1),
    ?assertEqual(Journal, [E || {_, E} <- Log]),
    Positions = [P || {P, _} <- Log],
    ?assertEqual(lists:usort(Positions), Positions),
    Head =
        case Positions of
            [] -> empty;
            _ -> lists:last(Positions)
        end,
    ?assertEqual({ok, Head}, Store:global_head()).
