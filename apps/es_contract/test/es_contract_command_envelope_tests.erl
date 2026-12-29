-module(es_contract_command_envelope_tests).

-include_lib("eunit/include/eunit.hrl").

-define(TARGET, {account, {tenant, 42}}).
-define(ID, <<123:128>>).

versioned_command_test() ->
    Payload = #{tags => [private], sequence => 2, headers => business_value},
    Data = es_contract_command:new(<<"deposit">>, 3, Payload),
    ?assertEqual(#{type => <<"deposit">>, schema_version => 3, payload => Payload}, Data),
    ?assertEqual({<<"deposit">>, 3}, es_contract_message:schema_id(Data)),
    #{headers := #{id := Id}} = Envelope = es_contract_command_envelope:new(?TARGET, Data),
    ?assertMatch(<<_:128>>, Id),
    ?assertEqual(
        #{headers => #{aggregate => ?TARGET, id => Id}, metadata => #{}, data => Data}, Envelope
    ),
    ?assertEqual(ok, es_contract_command_envelope:validate(Envelope)).

supplied_headers_test() ->
    Data = es_contract_command:new(transfer, 1, {from, 123}),
    Metadata = #{<<"tenant">> => 42, tags => [a, b], id => undefined},
    lists:foreach(
        fun(Revision) ->
            Headers = #{id => ?ID, aggregate => ?TARGET, expected_revision => Revision},
            Direct = #{headers => Headers, data => Data, metadata => Metadata},
            ?assertEqual(ok, es_contract_command_envelope:validate(Direct)),
            ?assertEqual(
                Direct,
                es_contract_command_envelope:new(
                    ?TARGET, Data, #{metadata => Metadata, id => ?ID, expected_revision => Revision}
                )
            )
        end,
        [0, 17]
    ).

invalid_messages_test() ->
    Data = #{type => ping, schema_version => 1, payload => undefined},
    InvalidVersions = [0, -1, 1.0, <<"1">>, undefined],
    lists:foreach(
        fun(V) -> ?assertError(function_clause, es_contract_command:new(ping, V, ignored)) end,
        InvalidVersions
    ),
    ?assertError(function_clause, es_contract_command:new(1, 1, ignored)),
    Invalid = [
        not_a_message,
        maps:remove(type, Data),
        maps:remove(schema_version, Data),
        maps:remove(payload, Data),
        Data#{type := 1},
        Data#{sequence => 0},
        Data#{metadata => #{}},
        Data#{schema_id => {ping, 1}}
        | [Data#{schema_version := V} || V <- InvalidVersions]
    ],
    lists:foreach(
        fun(Bad) ->
            ?assertMatch({error, _}, es_contract_message:validate(Bad)),
            ?assertError(
                {invalid_command_envelope, _}, es_contract_command_envelope:new(?TARGET, Bad)
            )
        end,
        Invalid
    ).

invalid_envelopes_test() ->
    Data = es_contract_command:new(ping, 1, undefined),
    Headers = #{id => ?ID, aggregate => ?TARGET},
    Envelope = #{headers => Headers, data => Data, metadata => #{}},
    BadHeaders = [
        undefined,
        maps:remove(id, Headers),
        maps:remove(aggregate, Headers),
        Headers#{aggregate := {<<"account">>, 42}},
        Headers#{aggregate := account},
        Headers#{sequence => 0},
        Headers#{expected_revison => 1},
        Headers#{expected_revision => 1, timeout => 10}
    ],
    Invalid = [
        not_an_envelope,
        maps:remove(headers, Envelope),
        maps:remove(metadata, Envelope),
        maps:remove(data, Envelope),
        Envelope#{sequence => 0},
        Envelope#{tags => []},
        Envelope#{timeout => 10},
        Envelope#{data := Data#{tags => []}},
        Envelope#{metadata := undefined},
        Envelope#{metadata := #{123 => invalid}}
        | [Envelope#{headers := H} || H <- BadHeaders]
    ],
    lists:foreach(
        fun(Bad) -> ?assertMatch({error, _}, es_contract_command_envelope:validate(Bad)) end,
        Invalid
    ),
    Options = [
        undefined,
        #{aggregate => ?TARGET},
        #{tags => []},
        #{sequence => 0},
        #{expected_revison => 0},
        #{metadata => []},
        #{metadata => #{{not_a_key} => true}}
    ],
    lists:foreach(
        fun(Bad) ->
            ?assertError(
                {invalid_command_envelope, _}, es_contract_command_envelope:new(?TARGET, Data, Bad)
            )
        end,
        Options
    ).

invalid_id_and_revision_test() ->
    Data = es_contract_command:new(ping, 1, undefined),
    Headers = #{aggregate => ?TARGET, id => ?ID},
    BadIds = [undefined, 1, <<0:120>>, <<0:127>>, <<0:129>>, <<0:136>>],
    BadRevisions = [undefined, -1, 0.0, <<"0">>],
    lists:foreach(
        fun(Options) ->
            Direct = #{headers => maps:merge(Headers, Options), data => Data, metadata => #{}},
            ?assertMatch({error, _}, es_contract_command_envelope:validate(Direct)),
            ?assertError(
                {invalid_command_envelope, _},
                es_contract_command_envelope:new(?TARGET, Data, Options)
            )
        end,
        [#{id => Id} || Id <- BadIds] ++ [#{expected_revision => R} || R <- BadRevisions]
    ).
