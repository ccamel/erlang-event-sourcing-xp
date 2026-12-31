-module(es_kernel_shutdown_tests).

-include_lib("eunit/include/eunit.hrl").

-export([start_probe/2]).

shutdown_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun empty_inventory/0,
        fun mixed_completion/0,
        fun partial_timeout/0,
        fun barrier_timeout/0,
        fun retirement_is_not_termination/0,
        fun activation_during_closure/0,
        fun append_before_retirement/0,
        {"forced stop leaves an unresolved append", fun() -> restart(forced) end},
        {"confirmed drain cannot settle an earlier append", fun() -> restart(orphan) end}
    ]}.

setup() ->
    ok = es_kernel_registry:register(?MODULE, #{
        domain => #{runtime => erlang, module => bank_account_aggregate}
    }),
    Root = filename:join([
        "_build", "test", "shutdown", binary:encode_hex(crypto:strong_rand_bytes(8))
    ]),
    Previous = application:get_env(es_store_file, root_dir),
    ok = application:set_env(es_store_file, root_dir, Root),
    ok = es_store_file:start(),
    Kernel = es_kernel_fixture:start(es_kernel_store:new(es_store_file), #{
        inactivity_timeout => infinity, drain_timeout => 250
    }),
    {Root, Previous, Kernel}.

cleanup({Root, Previous, Kernel}) ->
    ok = application:unset_env(es_store_file, barrier),
    ok = es_kernel_fixture:stop(Kernel),
    ok = es_store_file:stop(),
    case Previous of
        undefined -> ok = application:unset_env(es_store_file, root_dir);
        {ok, Dir} -> ok = application:set_env(es_store_file, root_dir, Dir)
    end,
    ok = file:del_dir_r(Root).

current() ->
    {ok, Instance} = es_kernel_instance:current(),
    Instance.

stream() -> {?MODULE, crypto:strong_rand_bytes(16)}.

command(Stream) ->
    es_contract_command_envelope:new(Stream, es_contract_command:new(deposit, 1, #{amount => 10})).

worker() ->
    {ok, Pid} = es_kernel_fixture:worker(stream(), #{inactivity_timeout => infinity}),
    {Pid, gen_server:call(Pid, discover)}.

prepare(Instance, Timeout) ->
    es_kernel_app:prep_stop(#{instance => Instance, drain_timeout => Timeout}).

assert_drain(#{drain := Result, inventory := Workers}, Expected, Completion, C, U, P) ->
    ?assertEqual(lists:sort(Expected), lists:sort(Workers)),
    ?assertEqual(length(Workers), C + U + P),
    ?assertEqual(
        {ok, #{
            completion => Completion,
            observations => #{confirmed => C, unconfirmed => U, pending => P}
        }},
        Result
    ).

empty_inventory() ->
    I = current(),
    State = prepare(I, 1000),
    assert_drain(State, [], completed, 0, 0, 0),
    ok = es_kernel_app:stop(State),
    ?assertEqual(closed, es_kernel_instance:lifecycle(I)),
    ?assertEqual({failed, kernel_unavailable}, es_kernel:dispatch(command(stream()))),
    ok = application:stop(es_kernel),
    ?assertEqual(retired, es_kernel_instance:lifecycle(I)).

%% Temporary children let the test separate acknowledgement, refusal and
%% death, including the interval after the witness is set but before exit.
probe(Mode) ->
    I = current(),
    {ok, Pid} = supervisor:start_child(es_kernel_instance:aggregate_sup(I), #{
        id => stream(),
        restart => temporary,
        shutdown => 100,
        start => {?MODULE, start_probe, [es_kernel_instance:id(I), Mode]}
    }),
    Pid.

start_probe(Id, Mode) ->
    {ok,
        spawn_link(fun() ->
            Inc = es_kernel_incarnation:new(),
            receive
                {'$gen_call', From, {retire, Id}} -> respond(Mode, From, Inc)
            end
        end)}.

respond(die, _, _) ->
    ok;
respond(refuse, From, _) ->
    gen_server:reply(From, {error, kernel_instance_changed}),
    await(finish);
respond(late, From, Inc) ->
    await(finish),
    ok = es_kernel_incarnation:retire(Inc),
    gen_server:reply(From, retired);
respond(linger, From, Inc) ->
    process_flag(trap_exit, true),
    ok = es_kernel_incarnation:retire(Inc),
    gen_server:reply(From, retired),
    await(finish).

await(Tag) ->
    receive
        Tag -> ok
    after 3000 -> error({missing, Tag})
    end.

down(Ref) ->
    receive
        {'DOWN', Ref, process, _, Reason} -> Reason
    after 2000 -> error(missing_down)
    end.

mixed_completion() ->
    I = current(),
    {Worker, Inc} = worker(),
    Dying = probe(die),
    State = prepare(I, 1000),
    assert_drain(State, [Worker, Dying], completed, 1, 1, 0),
    ?assert(es_kernel_incarnation:retired(Inc)),
    ?assertEqual(closed, es_kernel_instance:lifecycle(I)).

partial_timeout() ->
    I = current(),
    {Worker, Inc} = worker(),
    Dying = probe(die),
    Refusing = probe(refuse),
    Late = probe(late),
    Before = process_info(self(), monitors),
    State = prepare(I, 150),
    assert_drain(State, [Worker, Dying, Refusing, Late], timeout, 1, 1, 2),
    ?assert(es_kernel_incarnation:retired(Inc)),
    ?assertEqual(Before, process_info(self(), monitors)),
    lists:foreach(
        fun(Pid) ->
            Ref = monitor(process, Pid),
            Pid ! finish,
            ?assertEqual(normal, down(Ref))
        end,
        [Refusing, Late]
    ),
    receive
        {_, retired} -> error(late_reply)
    after 0 -> ok
    end.

barrier_timeout() ->
    I = current(),
    Sup = es_kernel_instance:aggregate_sup(I),
    {_, Inc} = worker(),
    ok = sys:suspend(Sup),
    Before = process_info(self(), monitors),
    State =
        try
            prepare(I, 100)
        after
            ok = sys:resume(Sup)
        end,
    ?assertEqual({error, {activation_barrier_failed, timeout}}, maps:get(drain, State)),
    ?assertNot(maps:is_key(inventory, State)),
    ?assertEqual(Before, process_info(self(), monitors)),
    ?assertEqual(closed, es_kernel_instance:lifecycle(I)),
    ?assertNot(es_kernel_incarnation:retired(Inc)),
    lose_authority(I),
    ok = es_kernel_app:stop(State),
    ?assertEqual(closed, es_kernel_instance:lifecycle(I)),
    ok = application:start(es_kernel),
    New = current(),
    ?assertEqual(retired, es_kernel_instance:lifecycle(I)),
    ?assertMatch(#{drain := {error, {activation_barrier_failed, _}}}, prepare(I, 1000)),
    ?assertEqual(New, current()).

lose_authority(I) ->
    Master = monitor(process, application_controller:get_master(es_kernel)),
    exit(es_kernel_instance:aggregate_sup(I), kill),
    _ = down(Master).

retirement_is_not_termination() ->
    I = current(),
    Survivor = probe(linger),
    true = group_leader(self(), Survivor),
    Ref = monitor(process, Survivor),
    try
        State = prepare(I, 1000),
        assert_drain(State, [Survivor], completed, 1, 0, 0),
        lose_authority(I),
        ok = es_kernel_app:stop(State),
        ?assert(is_process_alive(Survivor)),
        ?assertEqual(closed, es_kernel_instance:lifecycle(I))
    after
        Survivor ! finish,
        normal = down(Ref)
    end,
    ok = application:start(es_kernel),
    ?assertEqual(retired, es_kernel_instance:lifecycle(I)).

async(Fun) ->
    Owner = self(),
    spawn_monitor(fun() -> Owner ! {self(), Fun()} end).

result({Pid, Ref}) ->
    receive
        {Pid, Value} ->
            normal = down(Ref),
            Value;
        {'DOWN', Ref, process, Pid, Reason} ->
            error({failed, Reason})
    after 2000 -> error(missing_result)
    end.

%% Trace the actual request, not a delay or an assumption about scheduling.
with_head(Stream, Scenario) ->
    Session = trace:session_create(?MODULE, self(), []),
    try
        Sup = es_kernel_instance:aggregate_sup(current()),
        1 = trace:process(Session, Sup, true, [set_on_spawn, send]),
        Caller = async(fun() -> es_kernel:dispatch(command(Stream)) end),
        receive
            {trace, Pid, send, {'$gen_call', _, {read, {head, Stream}}}, _} -> Scenario(Pid, Caller)
        after 1500 -> error(missing_head)
        end
    after
        trace:session_destroy(Session)
    end.

prepare_behind(I, Worker) ->
    Session = trace:session_create(?MODULE, self(), []),
    try
        {Pid, _} =
            Task = async(fun() ->
                await(go),
                prepare(I, 1500)
            end),
        1 = trace:process(Session, Pid, true, [send]),
        Pid ! go,
        Id = es_kernel_instance:id(I),
        receive
            {trace, Pid, send, {'$gen_call', _, {retire, Id}}, Worker} -> Task
        after 1000 -> error(missing_retirement)
        end
    after
        trace:session_destroy(Session)
    end.

activation_during_closure() ->
    I = current(),
    Stream = stream(),
    {ok, Owner, Grant} = gen_statem:call(es_store_file, acquire),
    with_head(Stream, fun(Worker, Caller) ->
        Drain = prepare_behind(I, Worker),
        ?assertEqual(closed, es_kernel_instance:lifecycle(I)),
        ?assertEqual(
            {error, kernel_closing},
            es_kernel_aggregate_sup:start_child(
                es_kernel_instance:aggregate_sup(I),
                es_kernel_instance:id(I),
                stream(),
                #{},
                es_kernel_deadline:new(1000)
            )
        ),
        {ok, 0} = gen_statem:call(Owner, {submit, Grant, Stream, 0, []}),
        assert_drain(result(Drain), [Worker], completed, 1, 0, 0),
        ?assertEqual({failed, {resolution_failed, kernel_closing}}, result(Caller)),
        ?assertEqual({ok, 0}, es_store_file:head(Stream))
    end).

blocked_append(Stream) ->
    Test = self(),
    Hook = fun
        (before_rename) ->
            Test ! paused,
            await(resume);
        (_) ->
            ok
    end,
    ok = application:set_env(es_store_file, barrier, Hook),
    Envelope = command(Stream),
    Caller = async(fun() -> es_kernel:dispatch(Envelope) end),
    await(paused),
    {ok, {Stream, Pid, _, _}} = supervisor:which_child(es_kernel_aggregate_sup, Stream),
    {Envelope, Pid, Caller}.

append_before_retirement() ->
    I = current(),
    Stream = stream(),
    {_, Worker, Caller} = blocked_append(Stream),
    Drain = prepare_behind(I, Worker),
    es_store_file ! resume,
    ?assertEqual({committed, 1}, result(Caller)),
    assert_drain(result(Drain), [Worker], completed, 1, 0, 0),
    ?assertEqual({ok, 1}, es_store_file:head(Stream)).

restart(Mode) ->
    I = current(),
    {Idle, IdleInc} = worker(),
    Stream = stream(),
    {Envelope, Worker, Caller} = blocked_append(Stream),
    case Mode of
        forced ->
            ok;
        orphan ->
            ok = supervisor:terminate_child(es_kernel_aggregate_sup, Stream),
            ?assertNot(is_process_alive(Worker)),
            assert_drain(prepare(I, 1000), [Idle], completed, 1, 0, 0)
    end,
    ok = application:stop(es_kernel),
    ?assertMatch({unknown, {transmission, {worker_down, _}}}, result(Caller)),
    ?assert(es_kernel_incarnation:retired(IdleInc)),
    ?assertEqual(retired, es_kernel_instance:lifecycle(I)),
    ok = application:start(es_kernel),
    ?assertEqual(
        {error, kernel_instance_changed},
        es_kernel_mgr_aggregate:resolve(es_kernel_instance:id(I), Stream, infinity)
    ),
    %% The File owner still holds the accepted replacement. Only the successor's
    %% head can establish its outcome; the old worker and supervisor are gone.
    ok = application:unset_env(es_store_file, barrier),
    with_head(Stream, fun(_, Next) ->
        es_store_file ! resume,
        ?assertEqual({committed, 2}, result(Next))
    end),
    ?assertEqual(already_committed, es_kernel:dispatch(Envelope)),
    ?assertEqual({ok, 2}, es_store_file:head(Stream)).
