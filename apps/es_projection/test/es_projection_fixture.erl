-module(es_projection_fixture).

-behaviour(es_contract_event_schema).

-export([event/3, envelope/4, versions/0, upcast/1, await_subscription/1]).

event(StreamId, Sequence, Type) ->
    envelope(StreamId, Sequence, es_contract_event:new(Type, 1, #{}), #{}).

envelope(StreamId, Sequence, Event, Metadata) ->
    Command = es_contract_command_envelope:new(
        StreamId, es_contract_command:new(test, 1, #{}), #{metadata => Metadata}
    ),
    es_contract_event_envelope:new(Command, Sequence, erlang:system_time(millisecond), Event).

await_subscription(Pid) ->
    {Ref, Members} = es_kernel_notification:monitor_subscribers(es_store_ets),
    case lists:member(Pid, Members) of
        true ->
            ok;
        false ->
            receive
                {Ref, join, es_store_ets, [Pid]} -> ok
            after 1000 ->
                error(missing_subscription)
            end
    end.

versions() ->
    #{created => 1, updated => 1, fail => 1, renamed => 3}.

upcast(#{type := renamed, schema_version := 1, payload := Name}) ->
    {ok, #{display_name => Name}};
upcast(#{type := renamed, schema_version := 2, payload := #{display_name := <<>>}}) ->
    {error, empty_name};
upcast(#{type := renamed, schema_version := 2, payload := #{display_name := Name}}) ->
    {ok, #{name => Name}}.
