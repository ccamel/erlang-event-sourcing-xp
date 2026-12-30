-module(es_kernel_replay_tests).
-behaviour(es_contract_aggregate).
-behaviour(es_contract_event_store).
-behaviour(es_contract_snapshot_store).

-include_lib("eunit/include/eunit.hrl").

-export([init/0, snapshot_version/0, handle_command/2, apply_event/2]).
-export([head/1, global_head/0, read_stream/3, read_all/2, command_committed/2, append/3]).
-export([load_latest/2, store/1]).

replay_test_() ->
    {foreach, fun setup/0, fun teardown/1, [
        {"full replay and compatible snapshots cover the same history", fun suffixes/0},
        {"a failed replay never installs a partial prefix", fun replay_failures/0},
        {"membership failures precede preconditions and decisions", fun lookup_failure/0},
        {"a snapshot cannot substitute for a successful head", fun head_failure/0}
    ]}.

setup() ->
    ok = es_kernel_registry:register(?MODULE, #{domain => #{runtime => erlang, module => ?MODULE}}),
    ok = es_store_ets:start(),
    es_kernel_fixture:start(es_kernel_store:new(?MODULE, ?MODULE), #{}).

teardown(Cleanup) ->
    ok = es_kernel_fixture:stop(Cleanup),
    ok = es_store_ets:stop().

stream(Fault) -> {?MODULE, {self(), make_ref(), Fault}}.

start(Stream) ->
    es_kernel_fixture:worker(Stream, #{}).

check(Stream, Total) ->
    es_contract_command_envelope:new(Stream, es_contract_command:new(check, 1, Total)).

%% Two-event commands: after a snapshot at 100 the first ID is far outside the suffix.
seed(Stream, Revision) ->
    Command = es_contract_command_envelope:new(
        Stream, es_contract_command:new(add_pair, 1, Revision + 1), #{expected_revision => Revision}
    ),
    Batch = [
        es_contract_event_envelope:new(Command, N, 0, es_contract_event:new(added, 1, N))
     || N <- [Revision + 1, Revision + 2]
    ],
    {ok, _} = es_store_ets:append(Stream, Revision, Batch),
    Command.

total(N) -> N * (N + 1) div 2.

suffixes() ->
    Stream = stream(none),
    First = seed(Stream, 0),
    lists:foreach(fun(R) -> seed(Stream, R) end, lists:seq(2, 108, 2)),
    lists:foreach(
        fun(K) ->
            Origin =
                case K of
                    absent ->
                        [init, {read, {1, 111}}];
                    _ ->
                        ok = es_store_ets:store(
                            es_contract_snapshot:new(Stream, K, 1, 0, total(K))
                        ),
                        [version] ++ [{read, {K + 1, 111}} || K < 110]
                end,
            {ok, Worker} = start(Stream),
            try
                ?assertEqual([head, {snapshot, 110} | Origin], observations()),
                ?assertEqual(already_committed, es_kernel_aggregate:execute(Worker, First)),
                ?assertEqual([lookup], observations()),
                ?assertEqual(
                    accepted_noop, es_kernel_aggregate:execute(Worker, check(Stream, total(110)))
                ),
                ?assertEqual([lookup, decide], observations())
            after
                gen_server:stop(Worker)
            end
        end,
        [absent, 0, 100, 110]
    ).

replay_failures() ->
    lists:foreach(
        fun({Fault, Expected}) ->
            Stream = stream(Fault),
            seed(Stream, 0),
            seed(Stream, 2),
            ok = es_store_ets:store(es_contract_snapshot:new(Stream, 2, 1, 0, total(2))),
            ?assertEqual({error, {rehydration_failed, Expected}}, start(Stream)),
            ?assertEqual(
                [head, {snapshot, 4}, version, {read, {3, 5}} | extra_read(Fault)], observations()
            )
        end,
        [
            {gap, {unexpected_sequence, 3, 4}},
            {truncated, {incomplete_replay, 4, 3}},
            {page_failure, {read_failed, {storage_failure, unavailable}}}
        ]
    ).

extra_read(gap) -> [];
extra_read(_) -> [{read, {4, 5}}].

head_failure() ->
    Stream = stream(head_failure),
    ok = es_store_ets:store(es_contract_snapshot:new(Stream, 0, 1, 0, 0)),
    ?assertEqual(
        {error, {rehydration_failed, {head_failed, {storage_failure, unavailable}}}}, start(Stream)
    ),
    ?assertEqual([head], observations()).

lookup_failure() ->
    Stream = stream(lookup_failure),
    First = seed(Stream, 0),
    {ok, Worker} = start(Stream),
    try
        ?assertEqual([head, {snapshot, 2}, init, {read, {1, 3}}], observations()),
        lists:foreach(
            fun(Command) ->
                ?assertEqual(
                    {failed, {command_lookup_failed, {storage_failure, unavailable}}},
                    es_kernel_aggregate:execute(Worker, Command)
                ),
                ?assertEqual([lookup], observations())
            end,
            [First, check(Stream, total(2))]
        ),
        ?assertEqual({ok, 2}, es_store_ets:head(Stream))
    after
        gen_server:stop(Worker)
    end.

%% Replay observations precede readiness; command observations precede the reply.
observe(Operation) -> get(observer) ! {?MODULE, Operation}.

observations() ->
    receive
        {?MODULE, Operation} -> [Operation | observations()]
    after 0 -> []
    end.

head({_, {Observer, _, Fault}} = Stream) ->
    put(observer, Observer),
    observe(head),
    case Fault of
        head_failure -> {error, {storage_failure, unavailable}};
        _ -> es_store_ets:head(Stream)
    end.

global_head() -> es_store_ets:global_head().

read_all(Range, Limit) -> es_store_ets:read_all(Range, Limit).

append(Stream, Revision, Batch) -> es_store_ets:append(Stream, Revision, Batch).

store(Snapshot) -> es_store_ets:store(Snapshot).

load_latest({_, {Observer, _, _}} = Stream, Bound) ->
    put(observer, Observer),
    observe({snapshot, Bound}),
    es_store_ets:load_latest(Stream, Bound).

read_stream({_, {_, _, Fault}} = Stream, Range, Limit) ->
    observe({read, Range}),
    case {Fault, Range} of
        {gap, {3, 5}} -> es_store_ets:read_stream(Stream, {4, 5}, Limit);
        {truncated, {From, 5}} -> es_store_ets:read_stream(Stream, {From, 4}, Limit);
        {page_failure, {3, 5}} -> es_store_ets:read_stream(Stream, Range, 1);
        {page_failure, {4, 5}} -> {error, {storage_failure, unavailable}};
        _ -> es_store_ets:read_stream(Stream, Range, Limit)
    end.

command_committed({_, {_, _, Fault}} = Stream, Id) ->
    observe(lookup),
    case Fault of
        lookup_failure -> {error, {storage_failure, unavailable}};
        _ -> es_store_ets:command_committed(Stream, Id)
    end.

init() ->
    observe(init),
    0.

snapshot_version() ->
    observe(version),
    1.

handle_command(#{type := check, payload := Total}, Total) ->
    observe(decide),
    {accepted, []};
handle_command(_, _) ->
    observe(decide),
    {rejected, unexpected_command_or_state}.

apply_event(#{type := added, payload := Amount}, Total) -> Total + Amount.
