-module(es_kernel_registry_tests).
-include_lib("eunit/include/eunit.hrl").
-export([versions/0, upcast/1]).

%% A provider with controllable configuration, local to the registering process.
versions() ->
    case get(catalogue) of
        undefined -> error(unconfigured);
        Map -> Map
    end.
upcast(_) -> error(unexpected_upcast).

registration_validation_test() ->
    T = invalid_registration_test,
    Missing = nonexistent_domain_fixture,
    Unknown = {error, {unknown_aggregate_type, T}},
    ?assertEqual(Unknown, es_kernel_registry:domain(T)),
    ?assertEqual(Unknown, es_kernel_registry:event_schema(T)),
    ?assertEqual({error, invalid_registration}, es_kernel_registry:register(<<"type">>, #{})),
    lists:foreach(
        fun(R) ->
            ?assertEqual({error, invalid_registration}, es_kernel_registry:register(T, R))
        end,
        [invalid, [], #{runtime => erlang}, #{event_schema => 42}, #{extra => anything}]
    ),
    lists:foreach(
        fun(D) ->
            ?assertEqual(
                {error, invalid_domain_descriptor}, es_kernel_registry:register(T, #{domain => D})
            )
        end,
        [
            invalid,
            [],
            #{},
            #{runtime => <<"runtime">>},
            #{runtime => erlang},
            #{runtime => erlang, module => <<"module">>}
        ]
    ),
    lists:foreach(
        fun(D) ->
            ?assertEqual(
                {error, {domain_module_unavailable, Missing, nofile}},
                es_kernel_registry:register(T, #{domain => D})
            )
        end,
        [#{runtime => Missing}, #{runtime => erlang, module => Missing}]
    ),
    lists:foreach(
        fun(D) ->
            ?assertMatch(
                {error, {missing_domain_callbacks, _, [_ | _]}},
                es_kernel_registry:register(T, #{domain => D})
            )
        end,
        [#{runtime => es_kernel_aggregate}, #{runtime => erlang, module => es_kernel_test_runtime}]
    ),
    ?assertEqual(
        {error, {schema_not_found, Missing, nofile}},
        es_kernel_registry:register(T, #{event_schema => Missing})
    ),
    ?assertMatch(
        {error, {invalid_schema_provider, bank_account_aggregate, _}},
        es_kernel_registry:register(T, #{event_schema => bank_account_aggregate})
    ),
    D = #{runtime => erlang, module => bank_account_aggregate},
    Registration = #{domain => D, event_schema => ?MODULE},
    try
        lists:foreach(
            fun(Catalogue) ->
                put(catalogue, Catalogue),
                ?assertMatch(
                    {error, {invalid_schema_provider, ?MODULE, _}},
                    es_kernel_registry:register(T, Registration)
                ),
                ?assertEqual(Unknown, es_kernel_registry:domain(T)),
                ?assertEqual(Unknown, es_kernel_registry:event_schema(T))
            end,
            [undefined, [], #{1 => 1}, #{t => 0}, #{t => 1.5}, #{t => -1}]
        ),
        put(catalogue, #{deposited => 3}),
        ok = es_kernel_registry:register(T, Registration)
    after
        erase(catalogue)
    end,
    ok = es_kernel_registry:register(T, Registration),
    ?assertEqual({ok, D}, es_kernel_registry:domain(T)),
    {ok, S} = es_kernel_registry:event_schema(T),
    ?assertEqual({ok, 3}, es_kernel_event_schema:current_version(S, deposited)),
    ?assertEqual(undefined, es_kernel_domain:snapshot_version(D)).

read_only_registration_test() ->
    lists:foreach(
        fun({Type, Registration, Version}) ->
            ok = es_kernel_registry:register(Type, Registration),
            ?assertEqual({error, {domain_not_registered, Type}}, es_kernel_registry:domain(Type)),
            {ok, S} = es_kernel_registry:event_schema(Type),
            ?assertEqual({ok, Version}, es_kernel_event_schema:current_version(S, credited))
        end,
        [
            {read_only_default, #{}, 1},
            {read_only_explicit, #{event_schema => es_kernel_event_schema_tests}, 3}
        ]
    ).

concurrent_registration_test() ->
    Type = competing_registry_declarations,
    Parent = self(),
    Declarations = [
        #{
            domain => #{runtime => es_kernel_test_runtime, initial => 1},
            event_schema => es_kernel_event_schema_tests
        },
        #{domain => #{runtime => es_kernel_test_runtime, initial => 2}}
    ],
    Workers = [
        spawn_link(fun() ->
            receive
                go -> Parent ! {self(), D, es_kernel_registry:register(Type, D)}
            end
        end)
     || D <- Declarations
    ],
    [Pid ! go || Pid <- Workers],
    Results = [
        receive
            {Pid, D, Result} -> {D, Result}
        end
     || Pid <- Workers
    ],
    [{#{domain := Winner} = Published, ok}] = [R || {_, ok} = R <- Results],
    [{Other, {error, {registration_conflict, Type}}}] = [R || {_, {error, _}} = R <- Results],
    ?assertEqual(ok, es_kernel_registry:register(Type, Published)),
    ?assertEqual({error, {registration_conflict, Type}}, es_kernel_registry:register(Type, Other)),
    ?assertEqual({ok, Winner}, es_kernel_registry:domain(Type)),
    {ok, S} = es_kernel_registry:event_schema(Type),
    Expected =
        case Published of
            #{event_schema := _} -> 3;
            _ -> 1
        end,
    ?assertEqual({ok, Expected}, es_kernel_event_schema:current_version(S, credited)).
