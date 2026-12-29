-module(es_mnesia_barrier).
-moduledoc """
Pause the real, local OTP transaction protocol, not the store's retryable body.
Use a private VM: neither debugger state nor a suspended Mnesia manager may leak
into the test runner. Recompile the installed OTP forms unchanged with line
breakpoints. Fail on an unknown protocol instead of assuming source line numbers.
""".

-export([start/0, instrument/0, pause/2, arm/1, await/2, kill/1]).

start() ->
    Modules = [es_contract_event_store, es_event_store_cases, es_store_mnesia, ?MODULE],
    Paths = [filename:dirname(code:where_is_file(atom_to_list(M) ++ ".beam")) || M <- Modules],
    {ok, Peer, _} = peer:start_link(#{
        connection => standard_io, args => ["+D", "+S", "2", "-pa" | Paths]
    }),
    ok = peer:call(Peer, ?MODULE, instrument, []),
    Peer.

instrument() ->
    {ok, {mnesia_tm, [{abstract_code, {raw_abstract_v1, Forms}}]}} =
        beam_lib:chunks(code:which(mnesia_tm), [abstract_code]),
    {ok, mnesia_tm, Beam} = compile:forms(Forms, [beam_debug_info]),
    {module, mnesia_tm} = code:load_binary(mnesia_tm, "mnesia_tm.erl", Beam),
    %% OTP's single-node RAM path decides, applies, releases locks, then
    %% removes the coordinator. Death before that last send can cause redo.
    [Commit] = [
        Ops
     || {function, _, multi_commit, 5, Clauses} <- Forms,
        {clause, _, [{atom, _, sym_trans} | _], _, Body} <- Clauses,
        {'case', _, _, Branches} <- Body,
        {clause, _, [{atom, _, do_commit}], _, Ops} <- Branches
    ],
    [
        {call, Decision, {remote, _, _, {atom, _, note_decision}}, _},
        {call, Apply, {atom, _, do_dirty}, _},
        {call, _, {remote, _, _, {atom, _, release_tid}}, _},
        {op, Forget, '!', _, _}
    ] = Commit,
    persistent_term:put(?MODULE, #{
        before_publish => erl_anno:line(Decision),
        decided => erl_anno:line(Apply),
        before_reply => erl_anno:line(Forget)
    }).

line({Function, Arity}) ->
    {ok, Lines} = erl_debugger:breakpoints(mnesia_tm, Function, Arity),
    lists:min(maps:keys(Lines));
line(Point) ->
    maps:get(Point, persistent_term:get(?MODULE)).

arm(Point) ->
    ok = erl_debugger:breakpoint(mnesia_tm, line(Point), true).

pause(Point, Call) ->
    arm(Point),
    {Pid, Ref} = spawn_monitor(Call),
    {Pid, Ref, await(Point, Pid)}.

await(Point, Pid) ->
    Line = line(Point),
    receive
        {debugger_event, _, {breakpoint, Pid, _, Line, Resume}} ->
            ok = erl_debugger:breakpoint(mnesia_tm, Line, false),
            Resume;
        {'DOWN', _, process, Pid, Reason} ->
            error({missed_barrier, Point, Reason})
    after 5000 ->
        error({barrier_timeout, Point, process_info(Pid, current_stacktrace)})
    end.

kill({Pid, Ref, _Resume}) ->
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, killed} -> ok
    end.
