-module(es_snapshot_store_cases).
-moduledoc """
Behaviour shared by every snapshot store. The caller starts the backend and
supplies the module, a way to damage one stored snapshot and a way to reopen it.
""".

-include_lib("eunit/include/eunit.hrl").

-export([test_cases/1]).

-type backend() :: #{
    module := module(),
    corrupt := fun((es_contract_stream:id()) -> term()),
    reopen := fun(() -> term())
}.

-spec test_cases(backend()) -> [{string(), fun(() -> term())}].
test_cases(#{module := Store, corrupt := Corrupt, reopen := Reopen}) ->
    [
        {"missing snapshots and revision bounds", fun() -> bounds(Store) end},
        {"revision zero", fun() -> revision_zero(Store) end},
        {"replacement never regresses", fun() -> replacement(Store) end},
        {"racing writes keep the highest revision", fun() -> racing_writes(Store) end},
        {"state round-trips", fun() -> state_round_trip(Store, Reopen) end},
        {"stream identity is exact", fun() -> exact_identity(Store) end},
        {"invalid envelopes are rejected", fun() -> invalid_envelopes(Store) end},
        {"corruption is reported and repaired", fun() -> corruption(Store, Corrupt) end}
    ].

bounds(Store) ->
    Id = stream(),
    ?assertEqual(not_found, Store:load_latest(Id, 0)),
    ?assertEqual(not_found, Store:load_latest(Id, 1000)),
    Older = snapshot(Id, 100, older),
    ok = Store:store(Older),
    ?assertEqual(not_found, Store:load_latest(Id, 0)),
    ?assertEqual(not_found, Store:load_latest(Id, 99)),
    ?assertEqual({ok, Older}, Store:load_latest(Id, 100)),
    Newer = snapshot(Id, 150, newer),
    ok = Store:store(Newer),
    %% Retaining history is optional; exceeding the bound is not.
    ?assert(lists:member(Store:load_latest(Id, 120), [not_found, {ok, Older}])),
    ?assertEqual({ok, Newer}, Store:load_latest(Id, 150)),
    ?assertEqual({ok, Newer}, Store:load_latest(Id, 1 bsl 70)).

revision_zero(Store) ->
    Id = stream(),
    Initial = snapshot(Id, 0, initial),
    ok = Store:store(Initial),
    ?assertEqual({ok, Initial}, Store:load_latest(Id, 0)).

replacement(Store) ->
    Id = stream(),
    ok = Store:store(snapshot(Id, 5, first)),
    Replaced = (es_contract_snapshot:new(Id, 5, 2, 99, second))#{metadata := #{origin => retry}},
    ?assertEqual(ok, Store:store(Replaced)),
    ?assertEqual({ok, Replaced}, Store:load_latest(Id, 5)),
    ?assertEqual(ok, Store:store(snapshot(Id, 4, stale))),
    ?assertEqual({ok, Replaced}, Store:load_latest(Id, 5)),
    ?assertEqual(not_found, Store:load_latest(Id, 4)).

racing_writes(Store) ->
    Id = stream(),
    Parent = self(),
    Writers = [
        spawn_monitor(fun() ->
            receive
                go -> Parent ! {written, self(), Store:store(snapshot(Id, Revision, Revision))}
            end
        end)
     || Revision <- lists:seq(1, 20)
    ],
    lists:foreach(fun({Pid, _}) -> Pid ! go end, Writers),
    lists:foreach(
        fun({Pid, Monitor}) ->
            receive
                {written, Pid, Result} -> ?assertEqual(ok, Result);
                {'DOWN', Monitor, process, Pid, Reason} when Reason =/= normal -> error(Reason)
            end
        end,
        Writers
    ),
    ?assertEqual({ok, snapshot(Id, 20, 20)}, Store:load_latest(Id, 20)).

state_round_trip(Store, Reopen) ->
    Id = stream(),
    State = #{
        bytes => <<0, 128, 255>>,
        numeric_keys => #{1 => integer, 1.0 => float},
        big => 1 bsl 80,
        float => -1.5e300,
        text => <<"é 雪"/utf8>>,
        chars => "é雪",
        nested => {[], [1 | 2], #{<<"k">> => [true, null]}}
    },
    Snapshot = (snapshot(Id, 3, State))#{metadata := #{atom_key => 1, <<"binary">> => [2]}},
    ok = Store:store(Snapshot),
    Reopen(),
    ?assertEqual({ok, Snapshot}, Store:load_latest(Id, 3)).

exact_identity(Store) ->
    {Type, Unique} = stream(),
    Streams = [
        {Type, {Unique, Id}}
     || Id <- [1, 1.0, <<"1">>, "1", '1', '_', '$1', #{a => 1}, #{a => 1, b => 2}]
    ],
    lists:foreach(fun(Id) -> ok = Store:store(snapshot(Id, 1, Id)) end, Streams),
    lists:foreach(
        fun(Id) -> ?assertEqual({ok, snapshot(Id, 1, Id)}, Store:load_latest(Id, 1)) end,
        Streams
    ).

invalid_envelopes(Store) ->
    Id = stream(),
    #{headers := Headers} = Snapshot = snapshot(Id, 1, state),
    lists:foreach(
        fun(Invalid) ->
            ?assertMatch({error, {invalid_snapshot, _}}, Store:store(Invalid))
        end,
        [
            Snapshot#{headers := Headers#{snapshot_version := 0}},
            Snapshot#{headers := Headers#{revision := -1}},
            Snapshot#{headers := Headers#{type => extra}},
            Snapshot#{metadata := #{1 => numeric_key}},
            maps:remove(data, Snapshot)
        ]
    ),
    ?assertEqual(not_found, Store:load_latest(Id, 1)).

corruption(Store, Corrupt) ->
    Id = stream(),
    Snapshot = snapshot(Id, 3, state),
    ok = Store:store(Snapshot),
    Corrupt(Id),
    ?assertMatch({error, {corrupted_snapshot, _}}, Store:load_latest(Id, 3)),
    ?assertEqual(ok, Store:store(Snapshot)),
    ?assertEqual({ok, Snapshot}, Store:load_latest(Id, 3)).

%% Unique across runs: PostgreSQL keeps its rows.
stream() ->
    {snapshot_case, {erlang:system_time(), erlang:unique_integer([positive])}}.

snapshot(Id, Revision, State) ->
    es_contract_snapshot:new(Id, Revision, 1, 7, State).
