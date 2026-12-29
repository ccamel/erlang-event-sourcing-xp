-module(es_kernel_event_schema_tests).
-behaviour(es_contract_event_schema).
-export([versions/0, upcast/1]).
-include_lib("eunit/include/eunit.hrl").

versions() -> #{credited => 3, <<"retired">> => 1}.

upcast(#{type := credited, schema_version := 1, payload := N}) ->
    {ok, {credit, N}};
upcast(#{type := credited, schema_version := 2, payload := {credit, invalid}}) ->
    {error, bad_amount};
upcast(#{type := credited, schema_version := 2, payload := {credit, malformed}}) ->
    malformed;
upcast(#{type := credited, schema_version := 2, payload := {credit, crash}}) ->
    error(provider_bug);
upcast(#{type := credited, schema_version := 2, payload := {credit, N}}) ->
    {ok, #{amount => N}}.

catalogue_test() ->
    {ok, S} = es_kernel_event_schema:new(?MODULE),
    V1 = es_contract_event:new(credited, 1, 10),
    V2 = es_contract_event:new(credited, 2, {credit, 10}),
    V3 = es_contract_event:new(credited, 3, #{amount => 10}),
    lists:foreach(
        fun(E) ->
            ?assertEqual({ok, V3}, es_kernel_event_schema:normalize(S, E))
        end,
        [V1, V2, V3]
    ),
    ?assertEqual(ok, es_kernel_event_schema:validate(S, V3)),
    ?assertEqual(
        ok, es_kernel_event_schema:validate(S, es_contract_event:new(<<"retired">>, 1, old))
    ),
    lists:foreach(
        fun(V) ->
            ?assertEqual(
                {error, {unexpected_schema_version, {credited, V}, 3}},
                es_kernel_event_schema:validate(S, es_contract_event:new(credited, V, crash))
            )
        end,
        [1, 2, 4]
    ),
    ?assertEqual(
        {error, {unsupported_schema_version, {credited, 4}, 3}},
        es_kernel_event_schema:normalize(S, V3#{schema_version := 4})
    ),
    ?assertEqual(
        {error, {upcast_failed, {credited, 2}, bad_amount}},
        es_kernel_event_schema:normalize(S, V1#{payload := invalid})
    ),
    ?assertEqual(
        {error, {invalid_schema_transition, {credited, 2}}},
        es_kernel_event_schema:normalize(S, V1#{payload := malformed})
    ),
    ?assertError(provider_bug, es_kernel_event_schema:normalize(S, V1#{payload := crash})),
    Unknown = es_contract_event:new(unknown, 1, 42),
    lists:foreach(
        fun(Operation) ->
            ?assertEqual({error, {unknown_event_type, unknown}}, Operation(S, Unknown)),
            lists:foreach(
                fun(Bad) -> ?assertEqual({error, invalid_event}, Operation(S, Bad)) end,
                [
                    undefined,
                    maps:remove(payload, Unknown),
                    Unknown#{schema_version := 0},
                    Unknown#{type := 1},
                    Unknown#{schema_id => {unknown, 1}}
                ]
            )
        end,
        [fun es_kernel_event_schema:validate/2, fun es_kernel_event_schema:normalize/2]
    ),
    Default = es_kernel_event_schema:new(),
    ?assertEqual({ok, Unknown}, es_kernel_event_schema:normalize(Default, Unknown)),
    ?assertEqual(
        {error, {unsupported_schema_version, {credited, 2}, 1}},
        es_kernel_event_schema:normalize(Default, V2)
    ).
