-module(es_contract_event_envelope_tests).
-include_lib("eunit/include/eunit.hrl").

structure_test() ->
    Stream = {example, <<"123">>},
    Meta = #{command_id => application, recorded_at => yesterday, <<"other">> => #{}},
    Command = es_contract_command_envelope:new(
        Stream,
        es_contract_command:new(open, 7, #{}),
        #{metadata => Meta, id => <<1:128>>}
    ),
    Event = es_contract_event:new(opened, 2, {arbitrary, payload}),
    #{headers := #{id := <<_:128>> = Id} = H} =
        E = es_contract_event_envelope:new(Command, 1, 0, Event),
    ?assertEqual(
        #{
            headers => #{
                stream_id => Stream,
                command_id => <<1:128>>,
                sequence => 1,
                id => Id,
                recorded_at => 0
            },
            data => Event,
            metadata => Meta
        },
        E
    ),
    #{headers := #{id := Next}} = es_contract_event_envelope:new(Command, 2, 0, Event),
    ?assertNotEqual(Id, Next),
    Invalid =
        [
            E#{extra => 1},
            E#{metadata := #{123 => invalid}},
            E#{metadata := undefined},
            E#{data := maps:remove(schema_version, Event)},
            E#{data := Event#{extra => field}},
            E#{data := Event#{schema_version := 0}}
        ] ++
            [maps:remove(K, E) || K <- maps:keys(E)] ++
            [E#{headers := maps:remove(K, H)} || K <- maps:keys(H)] ++
            [
                E#{headers := Bad}
             || Bad <- [
                    H#{sequence := 0},
                    H#{sequence := 1.0},
                    H#{recorded_at := -1},
                    H#{recorded_at := 1.5},
                    H#{type => opened},
                    H#{stream_id := {1, id}},
                    H#{id := <<0:127>>},
                    H#{command_id := <<1:129>>}
                ]
            ],
    lists:foreach(
        fun(Bad) -> ?assertMatch({error, _}, es_contract_event_envelope:validate(Bad)) end, Invalid
    ),
    ?assertError({invalid_event_envelope, _}, es_contract_event_envelope:new(Command, 0, 0, Event)).
