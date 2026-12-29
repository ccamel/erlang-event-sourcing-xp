-module(es_runtime_wasm_qjs).
-moduledoc """
Runs one JSON request through a QuickJS WebAssembly command.

Each invocation gets a fresh WASM instance, a private read-only directory, no
network, deterministic random input, bounded memory, and a killable process.

`main(input)` returns `{"state": ...}` for `init` and `apply`, and either
`{"accepted": [...]}` or `{"rejected": ...}` for `decide`. Commands and events
use `type`, `schema_version` and `payload`. Type names are strings; emitted
types stay binaries. Values use UTF-8 binaries for strings and object keys,
lists, booleans, `null`, JavaScript safe integers and nonintegral floats.

The optional descriptor key `snapshot_version` declares the version of the
domain state. A domain without it is never snapshotted.
""".

-behaviour(es_contract_domain).

-export([init/1, handle_command/3, apply_event/3, snapshot_version/1, invoke/2]).

-define(DEFAULT_TIMEOUT, 5000).
-define(DEFAULT_LIMITS, #{fuel => infinity, max_memory_pages => 4096}).
-define(IS_JSON_NUMBER(N),
    ((is_integer(N) andalso abs(N) =< 9_007_199_254_740_991) orelse
        (is_float(N) andalso trunc(N) /= N))
).

-spec init(es_contract_domain:descriptor()) ->
    es_contract_domain:result(es_contract_aggregate:state()).
init(Domain) ->
    state_request(Domain, #{<<"op">> => <<"init">>}).

-spec handle_command(
    es_contract_domain:descriptor(),
    es_contract_command:t(),
    es_contract_aggregate:state()
) -> es_contract_domain:result(es_contract_aggregate:decision()).
handle_command(Domain, Command, State) ->
    Input = #{
        <<"op">> => <<"decide">>,
        <<"command">> => message(Command),
        <<"state">> => State
    },
    maybe
        {ok, Result} ?= invoke(Domain, Input),
        decision(Result)
    end.

-spec apply_event(
    es_contract_domain:descriptor(),
    es_contract_event:t(),
    es_contract_aggregate:state()
) -> es_contract_domain:result(es_contract_aggregate:state()).
apply_event(Domain, Event, State) ->
    state_request(Domain, #{
        <<"op">> => <<"apply">>,
        <<"event">> => message(Event),
        <<"state">> => State
    }).

-spec snapshot_version(es_contract_domain:descriptor()) ->
    es_contract_domain:result(es_contract_snapshot:version()).
snapshot_version(#{snapshot_version := Version}) ->
    {ok, Version};
snapshot_version(_) ->
    {error, {execution_failed, snapshot_version_not_declared}}.

message(#{type := Type, schema_version := Version, payload := Payload} = Message) when
    map_size(Message) =:= 3
->
    Name =
        case is_atom(Type) of
            true -> atom_to_binary(Type);
            false -> Type
        end,
    #{<<"type">> => Name, <<"schema_version">> => Version, <<"payload">> => Payload}.

state_request(Domain, Input) ->
    case invoke(Domain, Input) of
        {ok, #{<<"state">> := State} = Result} when map_size(Result) =:= 1 ->
            {ok, State};
        {ok, Result} ->
            {error, {invalid_result, {invalid_state, Result}}};
        {error, _} = Error ->
            Error
    end.

decision(#{<<"accepted">> := Events} = Result) when map_size(Result) =:= 1, is_list(Events) ->
    events(Events, []);
decision(#{<<"rejected">> := Reason} = Result) when map_size(Result) =:= 1 ->
    {ok, {rejected, Reason}};
decision(Result) ->
    {error, {invalid_result, {invalid_decision, Result}}}.

events([], Acc) ->
    {ok, {accepted, lists:reverse(Acc)}};
events(
    [
        #{<<"type">> := Type, <<"schema_version">> := Version, <<"payload">> := Payload} = Event
        | Rest
    ],
    Acc
) when
    map_size(Event) =:= 3, is_binary(Type), is_integer(Version), Version > 0
->
    events(Rest, [es_contract_event:new(Type, Version, Payload) | Acc]);
events([Invalid | _], _) ->
    {error, {invalid_result, {invalid_event, Invalid}}}.

-spec invoke(es_contract_domain:descriptor(), map()) -> es_contract_domain:result(term()).
invoke(#{module := ModulePath, source := SourcePath} = Domain, Input) ->
    maybe
        {ok, InputJson} ?= encode_input(Input),
        {ok, Module} ?= load_module(ModulePath),
        case file:read_file(SourcePath) of
            {ok, Source} ->
                Timeout = maps:get(timeout, Domain, ?DEFAULT_TIMEOUT),
                Limits = maps:merge(?DEFAULT_LIMITS, maps:get(limits, Domain, #{})),
                run(Module, script(Source, InputJson), Timeout, Limits);
            {error, Reason} ->
                {error, {execution_failed, {source_read_failed, Reason}}}
        end
    end.

load_module(Path) ->
    case wasm:load_file(Path) of
        {ok, _} = Ok -> Ok;
        {error, Reason} -> wasm_failure(module_load_failed, Reason)
    end.

encode_input(Input) ->
    try
        {ok, iolist_to_binary(json:encode(Input, fun encode/2))}
    catch
        throw:{unsupported_json_term, _} = Reason -> {error, {execution_failed, Reason}};
        throw:{unsupported_json_key, _} = Reason -> {error, {execution_failed, Reason}};
        error:{invalid_byte, _} = Reason -> {error, {execution_failed, Reason}};
        error:unexpected_end -> {error, {execution_failed, unexpected_end}}
    end.

encode(Map, Encode) when is_map(Map) ->
    maps:foreach(
        fun
            (Key, _) when is_binary(Key) -> ok;
            (Key, _) -> throw({unsupported_json_key, Key})
        end,
        Map
    ),
    json:encode_map(Map, Encode);
encode(Value, Encode) when
    is_binary(Value);
    is_boolean(Value);
    Value =:= null;
    ?IS_JSON_NUMBER(Value);
    %% Only a proper list: `length/1` fails the guard otherwise.
    is_integer(length(Value))
->
    json:encode_value(Value, Encode);
encode(Value, _) ->
    throw({unsupported_json_term, Value}).

script(Source, InputJson) ->
    [
        Source,
        <<"\n{\nconst result = main(JSON.parse(">>,
        json:encode_binary(InputJson),
        <<
            "));\n"
            "try {\n"
            "  print(JSON.stringify(result, function (key, value) {\n"
            "    const type = typeof value;\n"
            "    if (value !== this[key] || type === 'undefined' || type === 'function' ||\n"
            "        type === 'symbol' ||\n"
            "        (type === 'number' && (!Number.isFinite(value) || Object.is(value, -0))) ||\n"
            "        (value && type === 'object' && !Array.isArray(value) &&\n"
            "         Object.getPrototypeOf(value) !== null &&\n"
            "         Object.getPrototypeOf(value) !== Object.prototype))\n"
            "      throw new TypeError('unsupported JSON value for ' + key);\n"
            "    return value;\n"
            "  }));\n"
            "} catch (error) { print('invalid result: ' + error); }\n"
            "}\n"
        >>
    ].

run(Module, Script, Timeout, Limits) ->
    Base = application:get_env(
        es_runtime_wasm,
        wasm_scratch_dir,
        filename:basedir(user_cache, "es_runtime_wasm")
    ),
    Dir = filename:join(Base, integer_to_list(erlang:unique_integer([positive]))),
    ScriptPath = filename:join(Dir, "main.js"),
    try
        maybe
            ok ?= filelib:ensure_dir(ScriptPath),
            ok ?= file:write_file(ScriptPath, Script),
            collect(Module, Dir, Timeout, Limits)
        else
            {error, Reason} -> {error, {execution_failed, {scratch_failed, Reason}}}
        end
    after
        _ = file:del_dir_r(Dir)
    end.

collect(Module, Dir, Timeout, Limits) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Monitor} = spawn_monitor(fun() -> guarded_execute(Parent, Ref, Module, Dir, Limits) end),
    receive
        {Ref, Result} ->
            erlang:demonitor(Monitor, [flush]),
            Result;
        {'DOWN', Monitor, process, Pid, Reason} ->
            {error, {execution_failed, {worker_crashed, Reason}}}
    after Timeout ->
        Pid ! cancel,
        receive
            {'DOWN', Monitor, process, Pid, _} ->
                ok
        after 1000 ->
            exit(Pid, kill),
            erlang:demonitor(Monitor, [flush])
        end,
        receive
            {Ref, _} ->
                ok
        after 0 ->
            ok
        end,
        {error, timeout}
    end.

guarded_execute(Parent, Ref, Module, Dir, Limits) ->
    process_flag(trap_exit, true),
    ParentMonitor = erlang:monitor(process, Parent),
    Guard = self(),
    Worker = spawn_link(fun() -> Guard ! {worker_result, execute(Module, Dir, Limits)} end),
    try
        case await_worker(Parent, ParentMonitor, Worker) of
            {reply, Result} ->
                Parent ! {Ref, Result};
            {crashed, killed} when is_map_key(max_heap_words, Limits) ->
                Parent ! {Ref, {error, {resource_exhausted, max_heap_words}}};
            {crashed, Reason} ->
                Parent ! {Ref, {error, {execution_failed, {worker_crashed, Reason}}}};
            cancelled ->
                ok;
            parent_down ->
                ok
        end
    after
        _ = file:del_dir_r(Dir)
    end.

await_worker(Parent, ParentMonitor, Worker) ->
    receive
        cancel ->
            stop_worker(Worker),
            cancelled;
        {'DOWN', ParentMonitor, process, Parent, _} ->
            stop_worker(Worker),
            parent_down;
        {worker_result, Result} ->
            await_worker_exit(Parent, ParentMonitor, Worker, Result);
        {'EXIT', Worker, Reason} ->
            {crashed, Reason}
    after infinity ->
        {crashed, guard_timeout}
    end.

await_worker_exit(Parent, ParentMonitor, Worker, Result) ->
    receive
        cancel ->
            stop_worker(Worker),
            cancelled;
        {'DOWN', ParentMonitor, process, Parent, _} ->
            stop_worker(Worker),
            parent_down;
        {'EXIT', Worker, normal} ->
            {reply, Result};
        {'EXIT', Worker, Reason} ->
            {crashed, Reason}
    after infinity ->
        {crashed, guard_timeout}
    end.

stop_worker(Worker) ->
    exit(Worker, kill),
    receive
        {'EXIT', Worker, _} ->
            ok
    after 1000 ->
        ok
    end.

execute(Module, Dir, Limits) ->
    _ = maybe_limit_heap(Limits),
    Self = self(),
    Config = #{
        args => [<<"qjs">>, <<"main.js">>],
        env => #{},
        dirs => [{<<"/">>, Dir, read}],
        random => {seed, 0},
        clocks => [],
        net => none,
        stdout => fun(Data) ->
            Self ! {stdout, Data},
            ok
        end,
        stderr => fun(Data) ->
            Self ! {stderr, Data},
            ok
        end
    },
    WasmLimits = maps:remove(max_heap_words, Limits),
    case wasm:instantiate(Module, wasi_preview1:imports(Config), WasmLimits) of
        {error, Reason} ->
            wasm_failure(instantiate_failed, Reason);
        {ok, Instance} ->
            try
                decode_result(wasm:call(Instance, <<"_start">>, [], WasmLimits))
            after
                ok = wasm:destroy(Instance)
            end
    end.

maybe_limit_heap(#{max_heap_words := Words}) ->
    process_flag(max_heap_size, #{size => Words, kill => true, error_logger => true});
maybe_limit_heap(_) ->
    ok.

wasm_failure(_, #{class := exhaustion} = Reason) ->
    {error, {resource_exhausted, Reason}};
wasm_failure(Stage, Reason) ->
    {error, {execution_failed, {Stage, Reason}}}.

decode_result(CallResult) ->
    Stdout = drain(stdout, <<>>),
    Stderr = drain(stderr, <<>>),
    case CallResult of
        {ok, _} ->
            decode_json(Stdout, Stderr);
        {error, Error} ->
            case wasi_preview1:exit_code(Error) of
                {ok, 0} -> decode_json(Stdout, Stderr);
                {ok, Code} -> {error, {execution_failed, {guest_exit, Code, Stderr}}};
                error -> wasm_failure(call_failed, Error)
            end
    end.

%% QuickJS can print an uncaught exception on stderr and still exit with 0.
decode_json(<<>>, Stderr) when Stderr =/= <<>> ->
    {error, {execution_failed, {guest_exception, Stderr}}};
decode_json(Output, _) ->
    %% A guest can also write JSON straight to stdout and exit via WASI.
    Decoders = #{
        integer => fun(B) -> json_number(binary_to_integer(B)) end,
        float => fun(B) -> json_number(binary_to_float(B)) end,
        object_finish => fun json_object/2
    },
    try json:decode(Output, ok, Decoders) of
        {Result, ok, <<>>} -> {ok, Result};
        {_, _, _} -> invalid_json(Output)
    catch
        throw:invalid_json -> invalid_json(Output);
        error:unexpected_end -> invalid_json(Output);
        error:{invalid_byte, _} -> invalid_json(Output);
        error:{unexpected_sequence, _} -> invalid_json(Output)
    end.

json_number(Value) when ?IS_JSON_NUMBER(Value) -> Value;
json_number(_) -> throw(invalid_json).

json_object(Pairs, Acc) ->
    Map = maps:from_list(Pairs),
    case map_size(Map) =:= length(Pairs) of
        true -> {Map, Acc};
        false -> throw(invalid_json)
    end.

invalid_json(Output) ->
    {error, {invalid_result, {invalid_json, Output}}}.

drain(Channel, Acc) ->
    receive
        {Channel, Data} -> drain(Channel, <<Acc/binary, Data/binary>>)
    after 0 ->
        Acc
    end.
