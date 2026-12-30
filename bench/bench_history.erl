-module(bench_history).
-moduledoc "Model batches as {stream number, prior revision, command ID, count}.".
-export([prepare/2, batch/2, verify/3, stream/1, revision/2]).

stream(I) -> {bench, I}.
revision(#{heads := Heads}, I) -> maps:get(I, Heads, 0).

prepare(Store, #{history := Size, streams := Streams, payload := Bytes, seed := Seed}) ->
    Payload = rand:bytes_s(Bytes, rand:seed_s(exsss, Seed)),
    Data = es_contract_event:new(stored, 1, element(1, Payload)),
    %% Round-robin batches, with at least one batch per requested stream when possible.
    Width = min(25, max(1, Size div Streams)),
    seed(Store, Size, Streams, Width, 1, #{data => Data, heads => #{}, initial => []}).

seed(Store, 0, _, _, _, #{initial := Rev} = F) ->
    {ok, H} = Store:global_head(),
    F#{initial := lists:reverse(Rev), horizon => H};
seed(Store, Left, Streams, Width, K, #{heads := Heads, initial := Acc} = F) ->
    I = 1 + (K - 1) rem Streams,
    R = revision(F, I),
    N = min(Width, Left),
    B = {I, R, <<0:64, K:64>>, N},
    New = R + N,
    {ok, New} = Store:append(stream(I), R, batch(F, B)),
    seed(Store, Left - N, Streams, Width, K + 1, F#{heads := Heads#{I => New}, initial := [B | Acc]}).

batch(#{data := Data}, {I, R, Id, N}) ->
    [
        #{
            headers => #{
                stream_id => stream(I),
                sequence => S,
                command_id => Id,
                id => <<I:64, S:64>>,
                recorded_at => S
            },
            metadata => #{},
            data => Data
        }
     || S <- lists:seq(R + 1, R + N)
    ].

%% A fresh observer reads both views through infinity, not just the expected count.
%% Regenerate events from successful replies; never infer winners from storage.
verify(Store, #{initial := Initial, horizon := H} = F, Workers) ->
    Wins = lists:append([B || #{wins := B} <- Workers]),
    Losses = lists:append([L || #{losses := L} <- Workers]),
    All = Initial ++ Wins,
    Keys = maps:from_list([{{I, C}, true} || {I, _, C, _} <- All]),
    true = map_size(Keys) =:= length(All),
    Streams = maps:groups_from_list(fun({I, _, _, _}) -> I end, All),
    Heads = maps:map(
        fun(I, Bs) ->
            S = stream(I),
            End = lists:foldl(
                fun({_, R, C, N} = B, R) ->
                    {ok, true} = Store:command_committed(S, C),
                    Expected = batch(F, B),
                    {ok, Expected} = Store:read_stream(S, {R + 1, infinity}, N),
                    R + N
                end,
                0,
                lists:keysort(2, Bs)
            ),
            {ok, End} = Store:head(S),
            {ok, []} = Store:read_stream(S, {End + 1, infinity}, 1),
            End
        end,
        Streams
    ),
    lists:foreach(
        fun({I, C, Actual}) ->
            true = Actual =< maps:get(I, Heads),
            {ok, false} = Store:command_committed(stream(I), C)
        end,
        Losses
    ),
    Pending = maps:from_list([{{I, R}, B} || {I, R, _, _} = B <- Wins]),
    Last = global(Store, F, 0, [], Initial, Pending, [], #{}, empty),
    {ok, Last} = Store:global_head(),
    #{
        events => lists:sum(maps:values(Heads)),
        commands => length(All),
        initial_position => H,
        final_position => Last,
        stream_head => maps:get(1, Heads, 0)
    }.

global(Store, F, From, [], Seed, Pending, Rest, Heads, Last) ->
    case Store:read_all({From, infinity}, 1000) of
        {ok, []} when Seed =:= [], map_size(Pending) =:= 0, Rest =:= [] -> Last;
        {ok, [_ | _] = Page} when length(Page) =< 1000 ->
            global(Store, F, From, Page, Seed, Pending, Rest, Heads, Last)
    end;
global(Store, F, From, Page, [B | Seed], Pending, [], Heads, Last) ->
    global(Store, F, From, Page, Seed, Pending, batch(F, B), Heads, Last);
global(
    Store,
    F,
    From,
    [{_, #{headers := #{stream_id := {bench, I}}}} | _] = Page,
    [],
    Pending,
    [],
    Heads,
    Last
) ->
    {B, Left} = maps:take({I, maps:get(I, Heads, 0)}, Pending),
    global(Store, F, From, Page, [], Left, batch(F, B), Heads, Last);
global(Store, F, From, [{P, E} | Page], Seed, Pending, [E | Rest], Heads, _) when
    is_integer(P), P >= From
->
    {{bench, I}, S} = es_contract_event_envelope:key(E),
    case {Seed, Rest, E} of
        {[], [], #{headers := #{command_id := <<0:64, _:64>>}}} -> P = maps:get(horizon, F);
        _ -> ok
    end,
    global(Store, F, P + 1, Page, Seed, Pending, Rest, Heads#{I => S}, P).
