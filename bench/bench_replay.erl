-module(bench_replay).
-moduledoc "Time calls separately from the finite consumer, including its empty terminating page.".
-export([prepare/3]).

prepare(M, #{horizon := H} = F, #{op := read_all, page := Limit, history := Size}) ->
    To = H + 1,
    Expected = reference(M, F, To),
    fun() ->
        %% Refresh before each pass but intersect with the original workload prefix.
        {ok, Current} = M:global_head(),
        true = is_integer(Current) andalso Current >= H,
        scan(M, read_all, 0, To, Limit, Size, Expected)
    end;
prepare(M, F, #{op := read_stream, variant := V, page := Limit}) ->
    H = bench_history:revision(F, 1),
    {ok, H} = M:head(bench_history:stream(1)),
    {From, To} =
        case V of
            suffix -> {max(1, H - 49), H + 1};
            interval -> {1 + H div 4, 1 + max(1, 3 * H div 4)};
            _ -> {1, H + 1}
        end,
    Expected = lists:foldl(
        fun
            ({1, R, _, N} = B, Hash) when R < To - 1, R + N >= From ->
                lists:foldl(
                    fun
                        (#{headers := #{sequence := S}} = E, Acc) when S >= From, S < To ->
                            hash(E, Acc);
                        (_, Acc) ->
                            Acc
                    end,
                    Hash,
                    bench_history:batch(F, B)
                );
            (_, Hash) ->
                Hash
        end,
        0,
        maps:get(initial, F)
    ),
    fun() -> scan(M, read_stream, From, To, Limit, To - From, Expected) end.

%% Positions are opaque. Read them outside timing and pair with the exact fixture
%% in its known publication order. Never infer a count from the global head.
reference(M, #{initial := Initial} = F, To) ->
    {To, [], Hash} = lists:foldl(
        fun(B, Acc) ->
            lists:foldl(
                fun(E, {From, Tail, H}) ->
                    [{P, E} = Item | Rest] =
                        case Tail of
                            [] ->
                                {ok, Page} = M:read_all({From, To}, 1000),
                                Page;
                            _ ->
                                Tail
                        end,
                    true = P >= From andalso P < To,
                    {P + 1, Rest, hash(Item, H)}
                end,
                Acc,
                bench_history:batch(F, B)
            )
        end,
        {0, [], 0},
        Initial
    ),
    Hash.

scan(M, Op, From, To, Limit, Size, Expected) ->
    Expected = pages(M, Op, From, To, Limit, Size, 0),
    {ok, Size}.

pages(M, Op, From, To, Limit, Left, Hash) ->
    Range = {From, To},
    {ok, Page} = bench_meter:time(Op, fun() ->
        case Op of
            read_all -> M:read_all(Range, Limit);
            read_stream -> M:read_stream(bench_history:stream(1), Range, Limit)
        end
    end),
    Count = min(Limit, Left),
    Count = length(Page),
    case Page of
        [] ->
            Hash;
        _ ->
            {Next, Digest} = lists:foldl(
                fun(Item, {Lower, Acc}) ->
                    P =
                        case Item of
                            {Pos, _} -> Pos;
                            #{headers := #{sequence := Seq}} -> Seq
                        end,
                    true = is_integer(P) andalso P >= Lower andalso P < To,
                    {P + 1, hash(Item, Acc)}
                end,
                {From, Hash},
                Page
            ),
            pages(M, Op, Next, To, Limit, Left - Count, Digest)
    end.

hash(Item, Hash) -> erlang:phash2({Hash, Item}, 1 bsl 32).
