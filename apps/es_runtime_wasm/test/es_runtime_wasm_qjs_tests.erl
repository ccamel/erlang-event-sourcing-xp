-module(es_runtime_wasm_qjs_tests).

-include_lib("eunit/include/eunit.hrl").

-define(QJS_URL,
    "https://github.com/second-state/wasmedge-quickjs/releases/download/v0.5.0-alpha/wasmedge_quickjs.wasm"
).
-define(QJS_SHA256, <<"b8451261a244b7bc62ae95acb43882044aed2f3d5f08355889252b418ec89231">>).
-define(NORMAL_TYPE, wasm_test_campaign).
-define(TIMEOUT_TYPE, wasm_test_timeout_campaign).

suite_test_() ->
    TestCases = [
        {"WASM decides and persists events", fun wasm_decision/0},
        {"WASM no-op does not commit its command ID", {timeout, 30, fun wasm_noop/0}},
        {"Promotion guest decides and applies versioned events", {timeout, 30, fun promotion/0}},
        {"WASM emissions must already be current", fun wasm_invalid_emission/0},
        {"WASM refusal persists nothing", fun wasm_refusal/0},
        %% Rehydration spans several individually bounded guest invocations.
        {"WASM aggregate replays events", {timeout, 30, fun wasm_replay/0}},
        {"WASM aggregate rehydrates snapshots", {timeout, 30, fun wasm_snapshot_rehydration/0}},
        {"WASM execution failure persists nothing", fun wasm_execution_failure/0},
        {"WASM worker dies with caller", fun wasm_worker_lifecycle/0},
        {"WASM timeout crosses API boundary", {timeout, 10, fun wasm_timeout_api/0}},
        {"WASM JSON preserves __proto__", fun wasm_proto_key/0},
        {"WASM registry rejects conflicting descriptors", fun wasm_registry_conflict/0},
        {"WASM bridge enforces runtime limits", fun wasm_bridge_limits/0},
        {"WASM bridge handles WASI exit codes", fun wasm_guest_exit_codes/0},
        {"WASM bridge encodes JSON value shapes", fun wasm_json_term_shapes/0},
        {"WASM bridge rejects unsupported JSON", fun wasm_json_term_rejections/0},
        {"WASM bridge reports load and output failures", fun wasm_bridge_failures/0},
        {"WASM domain rejects invalid guest contracts",
            {timeout, 30, fun wasm_domain_invalid_results/0}},
        {"WASM domain wraps guest execution failures", fun wasm_domain_execution_failures/0}
    ],
    {foreach, fun setup/0, fun teardown/1, TestCases}.

setup() ->
    application:load(es_kernel),
    application:load(es_runtime_wasm),
    Env = [
        {App, Key, application:get_env(App, Key)}
     || {App, Key} <- [
            {es_kernel, event_store},
            {es_kernel, snapshot_store},
            {es_kernel, snapshot_interval},
            {es_runtime_wasm, wasm_scratch_dir}
        ]
    ],
    application:set_env(es_kernel, event_store, es_store_ets),
    application:set_env(es_kernel, snapshot_store, es_store_ets),
    application:set_env(es_kernel, snapshot_interval, 0),
    QjsModule = ensure_qjs(),
    SourcePath = fixture_path("campaign.js"),
    ok = filelib:ensure_dir(SourcePath),
    ok = file:write_file(SourcePath, fixture_source()),
    ScratchDir = fixture_path("scratch"),
    _ = file:del_dir_r(ScratchDir),
    application:set_env(es_runtime_wasm, wasm_scratch_dir, ScratchDir),
    {ok, StartedApps} = application:ensure_all_started([es_store_ets, es_runtime_wasm, es_kernel]),
    register_domains(QjsModule, SourcePath),
    {StartedApps, Env}.

teardown({StartedApps, Env}) ->
    lists:foreach(fun application:stop/1, lists:reverse(StartedApps)),
    _ = file:del_dir_r(fixture_path("scratch")),
    _ = file:delete(fixture_path("invalid-json.js")),
    _ = file:delete(fixture_path("invalid-domain.js")),
    _ = file:delete(fixture_path("failing-domain.js")),
    _ = file:delete(fixture_path("exit-zero.js")),
    _ = file:delete(fixture_path("exit-error.js")),
    _ = file:delete(fixture_path("duplicate-json.js")),
    lists:foreach(
        fun
            ({App, Key, {ok, Value}}) -> application:set_env(App, Key, Value);
            ({App, Key, undefined}) -> application:unset_env(App, Key)
        end,
        Env
    ),
    ok.

wasm_decision() ->
    Id = aggregate_id(),
    {ok, Pid} = start_aggregate(?NORMAL_TYPE, Id, #{}),
    Metadata = #{
        correlation_id => <<"wasm-request">>,
        causation_id => <<"wasm-command">>,
        tags => [<<"tenant:wasm">>]
    },
    Envelope = es_contract_command_envelope:new(
        {?NORMAL_TYPE, Id}, command(open), #{metadata => Metadata, expected_revision => 0}
    ),
    #{headers := #{id := CommandId}} = Envelope,
    ?assertEqual({committed, 1}, es_kernel_aggregate:execute(Pid, Envelope)),
    [Event] = events(?NORMAL_TYPE, Id),
    ?assertEqual(
        es_contract_event:new(<<"opened">>, 1, #{<<"budget">> => 100}), maps:get(data, Event)
    ),
    ?assertEqual(Metadata, maps:get(metadata, Event)),
    ?assertMatch(
        #{
            id := <<_:128>>,
            stream_id := {?NORMAL_TYPE, Id},
            sequence := 1,
            command_id := CommandId,
            recorded_at := _
        },
        maps:get(headers, Event)
    ),
    ok = gen_server:stop(Pid).

wasm_noop() ->
    Id = aggregate_id(),
    {ok, Pid} = start_aggregate(?NORMAL_TYPE, Id, #{}),
    Check = envelope(?NORMAL_TYPE, Id, check_new),
    ?assertEqual(accepted_noop, es_kernel_aggregate:execute(Pid, Check)),
    ?assertEqual([], events(?NORMAL_TYPE, Id)),
    ?assertEqual(
        {committed, 1}, es_kernel_aggregate:execute(Pid, envelope(?NORMAL_TYPE, Id, open))
    ),
    ?assertEqual({rejected, <<"already_open">>}, es_kernel_aggregate:execute(Pid, Check)),
    ok = gen_server:stop(Pid).

promotion() ->
    Source = filename:join(code:priv_dir(es_xp), "promotion_campaign.js"),
    Domain = domain(ensure_qjs(), Source, 5000),
    {ok, New} = es_kernel_domain:init(Domain),
    Budget = #{<<"budget">> => 100},
    Open = es_contract_command:new(open_campaign, 1, Budget),
    Opened = es_contract_event:new(<<"campaign_opened">>, 1, Budget),
    ?assertEqual({ok, {accepted, [Opened]}}, es_kernel_domain:handle_command(Domain, Open, New)),
    {ok, Active} = es_kernel_domain:apply_event(Domain, Opened, New),
    Claim = es_contract_command:new(claim_discount, 1, #{
        <<"customer_id">> => <<"alice">>, <<"cart_total">> => 200, <<"tier">> => <<"gold">>
    }),
    Granted = es_contract_event:new(<<"discount_granted">>, 1, #{
        <<"customer_id">> => <<"alice">>, <<"amount">> => 40
    }),
    ?assertEqual(
        {ok, {accepted, [Granted]}}, es_kernel_domain:handle_command(Domain, Claim, Active)
    ),
    {ok, Claimed} = es_kernel_domain:apply_event(Domain, Granted, Active),
    ?assertEqual(60, maps:get(<<"budget_remaining">>, Claimed)),
    ?assertEqual(
        {ok, {rejected, <<"already_claimed">>}},
        es_kernel_domain:handle_command(Domain, Claim, Claimed)
    ).

wasm_invalid_emission() ->
    Id = aggregate_id(),
    ?assertEqual(
        {failed, {event_validation_failed, 1, {unexpected_schema_version, {<<"claimed">>, 3}, 1}}},
        es_kernel:dispatch(envelope(?NORMAL_TYPE, Id, future))
    ),
    ?assertEqual([], events(?NORMAL_TYPE, Id)).

wasm_refusal() ->
    Id = aggregate_id(),
    {ok, Pid} = start_aggregate(?NORMAL_TYPE, Id, #{}),
    ?assertEqual(
        {rejected, <<"rejected">>},
        es_kernel_aggregate:execute(Pid, envelope(?NORMAL_TYPE, Id, reject))
    ),
    ?assertEqual([], events(?NORMAL_TYPE, Id)),
    ok = gen_server:stop(Pid).

wasm_replay() ->
    Id = aggregate_id(),
    {ok, Pid1} = start_aggregate(?NORMAL_TYPE, Id, #{}),
    ?assertEqual(
        {committed, 1}, es_kernel_aggregate:execute(Pid1, envelope(?NORMAL_TYPE, Id, open))
    ),
    ?assertEqual(
        {committed, 2}, es_kernel_aggregate:execute(Pid1, envelope(?NORMAL_TYPE, Id, claim))
    ),
    ok = gen_server:stop(Pid1),
    {ok, Pid2} = start_aggregate(?NORMAL_TYPE, Id, #{}),
    ?assertEqual(
        {rejected, <<"already_claimed">>},
        es_kernel_aggregate:execute(Pid2, envelope(?NORMAL_TYPE, Id, claim))
    ),
    ok = gen_server:stop(Pid2).

wasm_snapshot_rehydration() ->
    Id = aggregate_id(),
    {ok, Pid1} = start_aggregate(?NORMAL_TYPE, Id, #{snapshot_interval => 1}),
    ?assertEqual(
        {committed, 1}, es_kernel_aggregate:execute(Pid1, envelope(?NORMAL_TYPE, Id, open))
    ),
    %% Synchronous stop waits for the post-commit snapshot before we read it.
    ok = gen_server:stop(Pid1),
    ?assertMatch(
        {ok, #{
            headers := #{revision := 1, snapshot_version := 1},
            data := #{<<"claimed">> := false, <<"status">> := <<"open">>}
        }},
        es_kernel_store:load_snapshot(es_kernel_app:get_store_context(), {?NORMAL_TYPE, Id}, 1)
    ),
    {ok, Pid2} = start_aggregate(?NORMAL_TYPE, Id, #{}),
    ?assertEqual(
        {committed, 2}, es_kernel_aggregate:execute(Pid2, envelope(?NORMAL_TYPE, Id, claim))
    ),
    ok = gen_server:stop(Pid2).

wasm_execution_failure() ->
    Id = aggregate_id(),
    ?assertMatch(
        {failed, {execution_failed, {execution_failed, _}}},
        es_kernel:dispatch(envelope(?NORMAL_TYPE, Id, crash))
    ),
    ?assertEqual([], events(?NORMAL_TYPE, Id)).

wasm_worker_lifecycle() ->
    SourcePath = fixture_path("campaign.js"),
    ScratchDir = fixture_path("scratch"),
    Domain = #{
        runtime => es_runtime_wasm_qjs,
        module => ensure_qjs(),
        source => SourcePath,
        timeout => 60000
    },
    Caller = spawn(fun() -> es_runtime_wasm_qjs:invoke(Domain, #{<<"op">> => <<"loop">>}) end),
    wait_for_children(ScratchDir, 100),
    exit(Caller, kill),
    wait_for_empty_directory(ScratchDir, 100).

wasm_timeout_api() ->
    Id = aggregate_id(),
    Started = erlang:monotonic_time(millisecond),
    ?assertEqual(
        {failed, {execution_failed, timeout}},
        es_kernel:dispatch(envelope(?TIMEOUT_TYPE, Id, slow))
    ),
    ?assert(erlang:monotonic_time(millisecond) - Started >= 6000).

wasm_proto_key() ->
    Domain = #{
        runtime => es_runtime_wasm_qjs,
        module => ensure_qjs(),
        source => fixture_path("campaign.js")
    },
    ?assertMatch(
        {ok, #{<<"__proto__">> := #{<<"value">> := 42}}},
        es_runtime_wasm_qjs:invoke(
            Domain,
            #{<<"op">> => <<"echo">>, <<"__proto__">> => #{<<"value">> => 42}}
        )
    ).

wasm_registry_conflict() ->
    Domain = domain(ensure_qjs(), fixture_path("campaign.js"), 5001),
    ?assertEqual(
        {error, {registration_conflict, ?NORMAL_TYPE}},
        es_kernel_registry:register(?NORMAL_TYPE, #{domain => Domain})
    ).

wasm_bridge_limits() ->
    Domain = domain(ensure_qjs(), fixture_path("campaign.js"), 5000),
    ?assertMatch(
        {error, {resource_exhausted, #{class := exhaustion, kind := out_of_fuel}}},
        es_kernel_domain:init(Domain#{limits => #{fuel => 1}})
    ),
    ?assertMatch(
        {error, {resource_exhausted, #{class := exhaustion, kind := memory_limit}}},
        es_kernel_domain:init(Domain#{limits => #{max_memory_pages => 0}})
    ),
    ?assertMatch(
        {error, {execution_failed, {worker_crashed, _}}},
        es_runtime_wasm_qjs:invoke(
            Domain#{limits => #{max_heap_words => not_an_integer}},
            #{<<"op">> => <<"echo">>}
        )
    ),
    ?assertMatch(
        {ok, #{<<"op">> := <<"echo">>}},
        es_runtime_wasm_qjs:invoke(
            Domain#{limits => #{max_heap_words => 16_777_216}},
            #{<<"op">> => <<"echo">>}
        )
    ).

wasm_guest_exit_codes() ->
    ZeroExitDomain = source_domain(
        "exit-zero.js",
        <<
            "import * as std from 'std';\n"
            "function main(_input) { std.out.puts('{\"state\":{}}'); std.exit(0); }\n"
        >>
    ),
    ?assertEqual(
        {ok, #{<<"state">> => #{}}},
        es_runtime_wasm_qjs:invoke(ZeroExitDomain, #{<<"op">> => <<"init">>})
    ),
    Duplicate = source_domain(
        "duplicate-json.js",
        <<
            "import * as std from 'std';\n"
            "function main() { std.out.puts('{\"state\":1,\"state\":2}'); std.exit(0); }\n"
        >>
    ),
    ?assertMatch({error, {invalid_result, {invalid_json, _}}}, es_kernel_domain:init(Duplicate)),
    ErrorExitDomain = source_domain(
        "exit-error.js",
        <<"import * as std from 'std';\nfunction main(_input) { std.exit(13); }\n">>
    ),
    ?assertMatch(
        {error, {execution_failed, {guest_exit, 13, _}}},
        es_runtime_wasm_qjs:invoke(ErrorExitDomain, #{<<"op">> => <<"init">>})
    ).

wasm_json_term_shapes() ->
    Domain = domain(ensure_qjs(), fixture_path("campaign.js"), 5000),
    Input = #{
        <<"values">> => [true, false, null, [1, <<"two">>, 2.5], 9_007_199_254_740_991],
        <<"op">> => <<"echo">>
    },
    ?assertEqual({ok, Input}, es_runtime_wasm_qjs:invoke(Domain, Input)).

wasm_json_term_rejections() ->
    Domain = domain(ensure_qjs(), fixture_path("campaign.js"), 5000),
    lists:foreach(
        fun(Value) ->
            Command = es_contract_command:new(open, 2, #{<<"budget">> => Value}),
            ?assertEqual(
                {error, {execution_failed, {unsupported_json_term, Value}}},
                es_kernel_domain:handle_command(Domain, Command, #{})
            )
        end,
        [self(), {1, 2}, available, [1 | 2], 1.0, 9_007_199_254_740_992]
    ),
    ?assertEqual(
        {error, {execution_failed, {unsupported_json_key, budget}}},
        es_runtime_wasm_qjs:invoke(Domain, #{budget => 1, <<"budget">> => 2})
    ),
    ?assertMatch(
        {error, {execution_failed, {invalid_byte, _}}},
        es_runtime_wasm_qjs:invoke(Domain, #{<<"bad">> => <<255>>})
    ).

wasm_bridge_failures() ->
    SourcePath = fixture_path("campaign.js"),
    Domain = domain(ensure_qjs(), SourcePath, 5000),
    ?assertMatch(
        {error, {execution_failed, {module_load_failed, _}}},
        es_runtime_wasm_qjs:invoke(Domain#{module => fixture_path("missing.wasm")}, #{})
    ),
    ?assertMatch(
        {error, {execution_failed, {source_read_failed, _}}},
        es_runtime_wasm_qjs:invoke(Domain#{source => fixture_path("missing.js")}, #{})
    ),
    InvalidJsonDomain = source_domain(
        "invalid-json.js",
        <<"function main(_input) { return undefined; }\n">>
    ),
    ?assertMatch(
        {error, {invalid_result, {invalid_json, _}}},
        es_runtime_wasm_qjs:invoke(InvalidJsonDomain, #{<<"op">> => <<"echo">>})
    ).

wasm_domain_invalid_results() ->
    Domain = source_domain(
        "invalid-domain.js",
        <<
            "function main(input) {\n"
            "  if (input.op === 'init') return {};\n"
            "  if (input.op === 'apply' && input.event.type === 'second') return {state: input.event};\n"
            "  if (input.op === 'apply') return {state: {}, error: 'ignored'};\n"
            "  if (input.command.type === 'ambiguous') return {accepted: [], rejected: 'no'};\n"
            "  if (input.command.type === 'legacy') return {events: []};\n"
            "  if (input.command.type === 'lossy') return {rejected: {x: NaN}};\n"
            "  const valid = {type: 'first', schema_version: 1, payload: {}};\n"
            "  return {accepted: [valid, input.command.payload]};\n"
            "}\n"
        >>
    ),
    ?assertEqual({error, {invalid_result, {invalid_state, #{}}}}, es_kernel_domain:init(Domain)),
    ?assertMatch(
        {error, {invalid_result, {invalid_state, _}}},
        es_kernel_domain:apply_event(Domain, es_contract_event:new(<<"opened">>, 1, #{}), #{})
    ),
    lists:foreach(
        fun(Type) ->
            ?assertMatch(
                {error, {invalid_result, {invalid_decision, _}}},
                es_kernel_domain:handle_command(Domain, command(Type), #{})
            )
        end,
        [ambiguous, legacy]
    ),
    ?assertMatch(
        {error, {invalid_result, {invalid_json, _}}},
        es_kernel_domain:handle_command(Domain, command(lossy), #{})
    ),
    Event = #{<<"type">> => <<"second">>, <<"schema_version">> => 3, <<"payload">> => #{}},
    First = es_contract_event:new(<<"first">>, 1, #{}),
    Second = es_contract_event:new(<<"second">>, 3, #{}),
    ?assertEqual(
        {ok, {accepted, [First, Second]}},
        es_kernel_domain:handle_command(Domain, es_contract_command:new(emit, 1, Event), #{})
    ),
    ?assertEqual({ok, Event}, es_kernel_domain:apply_event(Domain, Second, #{})),
    lists:foreach(
        fun(Invalid) ->
            ?assertEqual(
                {error, {invalid_result, {invalid_event, Invalid}}},
                es_kernel_domain:handle_command(
                    Domain, es_contract_command:new(emit, 1, Invalid), #{}
                )
            )
        end,
        [
            maps:remove(<<"schema_version">>, Event),
            Event#{<<"schema_version">> := 0},
            Event#{<<"type">> := null},
            Event#{<<"extra">> => true}
        ]
    ).

wasm_domain_execution_failures() ->
    Domain = source_domain(
        "failing-domain.js",
        <<"function main(_input) { throw new Error('boom'); }\n">>
    ),
    ?assertMatch({error, {execution_failed, _}}, es_kernel_domain:init(Domain)),
    ?assertMatch(
        {error, {execution_failed, _}},
        es_kernel_domain:apply_event(Domain, es_contract_event:new(<<"opened">>, 1, #{}), #{})
    ).

register_domains(QjsModule, SourcePath) ->
    ok = es_kernel_registry:register(?NORMAL_TYPE, #{domain => domain(QjsModule, SourcePath, 5000)}),
    ok = es_kernel_registry:register(?TIMEOUT_TYPE, #{domain => domain(QjsModule, SourcePath, 6000)}).

domain(QjsModule, SourcePath, Timeout) ->
    #{
        runtime => es_runtime_wasm_qjs,
        module => QjsModule,
        source => SourcePath,
        snapshot_version => 1,
        timeout => Timeout,
        limits => #{fuel => infinity, max_memory_pages => 4096}
    }.

source_domain(Name, Source) ->
    SourcePath = fixture_path(Name),
    ok = file:write_file(SourcePath, Source),
    domain(ensure_qjs(), SourcePath, 5000).

start_aggregate(Type, Id, Opts) ->
    es_kernel_aggregate:start_link(
        Type,
        Id,
        es_kernel_app:get_store_context(),
        maps:merge(#{timeout => 60000}, Opts)
    ).

envelope(Type, Id, CommandType) ->
    es_contract_command_envelope:new({Type, Id}, command(CommandType)).

command(open) ->
    es_contract_command:new(open, 2, #{<<"budget">> => 100});
command(Type) ->
    es_contract_command:new(Type, 1, #{}).

events(Type, Id) ->
    Store = es_kernel_app:get_store_context(),
    Stream = {Type, Id},
    {ok, Head} = es_kernel_store:head(Store, Stream),
    {ok, Events} = es_kernel_store:read_stream(Store, Stream, {1, infinity}, Head + 1),
    Events.

aggregate_id() ->
    integer_to_binary(erlang:unique_integer([monotonic, positive])).

wait_for_children(Dir, Attempts) when Attempts > 0 ->
    case file:list_dir(Dir) of
        {ok, [_ | _]} ->
            ok;
        _ ->
            timer:sleep(10),
            wait_for_children(Dir, Attempts - 1)
    end;
wait_for_children(Dir, 0) ->
    error({worker_scratch_not_created, Dir}).

wait_for_empty_directory(Dir, Attempts) when Attempts > 0 ->
    case file:list_dir(Dir) of
        {ok, []} ->
            ok;
        _ ->
            timer:sleep(10),
            wait_for_empty_directory(Dir, Attempts - 1)
    end;
wait_for_empty_directory(Dir, 0) ->
    error({worker_scratch_not_removed, Dir}).

ensure_qjs() ->
    Path = fixture_path("qjs.wasm"),
    ExpectedHash = binary:decode_hex(?QJS_SHA256),
    case file:read_file(Path) of
        {ok, Qjs} when byte_size(Qjs) > 0 ->
            case crypto:hash(sha256, Qjs) =:= ExpectedHash of
                true -> Path;
                false -> download_qjs(Path, ExpectedHash)
            end;
        _ ->
            download_qjs(Path, ExpectedHash)
    end.

download_qjs(Path, ExpectedHash) ->
    PartPath = Path ++ ".part",
    ok = filelib:ensure_dir(PartPath),
    _ = os:cmd("curl -fsSL " ++ ?QJS_URL ++ " -o " ++ PartPath),
    try
        {ok, Qjs} = file:read_file(PartPath),
        true = (crypto:hash(sha256, Qjs) =:= ExpectedHash),
        ok = file:rename(PartPath, Path),
        Path
    after
        _ = file:delete(PartPath)
    end.

fixture_path(Name) ->
    filename:join([filename:basedir(user_cache, "es_kernel_wasm_test"), Name]).

fixture_source() ->
    <<
        "function main(input) {\n"
        "  if (input.op === 'echo') return input;\n"
        "  if (input.op === 'loop') { for (;;) {} }\n"
        "  if (input.op === 'init') return {state: {status: 'new', claimed: false}};\n"
        "  if (input.op === 'decide') {\n"
        "    switch (input.command.type) {\n"
        "      case 'check_new':\n"
        "        return input.state.status === 'new' ? {accepted: []} : {rejected: 'already_open'};\n"
        "      case 'open':\n"
        "        if (Object.keys(input.command).length !== 3 || input.command.schema_version !== 2 ||\n"
        "            input.command.payload.budget !== 100) return {rejected: 'invalid_command'};\n"
        "        if (input.state.status !== 'new') return {rejected: 'invalid'};\n"
        "        return {accepted: [{type: 'opened', schema_version: 1, payload: {budget: 100}}]};\n"
        "      case 'claim':\n"
        "        if (input.state.claimed) return {rejected: 'already_claimed'};\n"
        "        return {accepted: [{type: 'claimed', schema_version: 1, payload: {}}]};\n"
        "      case 'future': return {accepted: [{type: 'claimed', schema_version: 3, payload: {}}]};\n"
        "      case 'reject': return {rejected: 'rejected'};\n"
        "      case 'crash': throw new Error('boom');\n"
        "      case 'slow': for (;;) {}\n"
        "      default: return {rejected: 'invalid'};\n"
        "    }\n"
        "  }\n"
        "  if (input.op === 'apply') {\n"
        "    if (Object.keys(input.event).length !== 3 || input.event.schema_version !== 1)\n"
        "      throw new Error('invalid event');\n"
        "    if (input.event.type === 'opened' && input.event.payload.budget === 100)\n"
        "      return {state: {status: 'open', claimed: false}};\n"
        "    if (input.event.type === 'claimed') return {state: {status: input.state.status, claimed: true}};\n"
        "    throw new Error('unknown event');\n"
        "  }\n"
        "  throw new Error('invalid operation');\n"
        "}\n"
    >>.
