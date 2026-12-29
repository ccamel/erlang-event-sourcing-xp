-module(es_projection_filtered).

-behaviour(es_contract_projection).

-export([init/0, name/0, handle_event/3, event_filter/1]).

init() ->
    [].

name() ->
    filtered_projection.

event_filter(#{headers := #{stream_id := {projection_user, _}}}) ->
    true;
event_filter(_) ->
    false.

handle_event(#{metadata := #{observer := Observer}} = Envelope, Position, State) ->
    Observer ! {delivered, Envelope, Position},
    {ok, State};
handle_event(#{data := #{type := Type}}, Position, State) ->
    {ok, State ++ [{Type, Position}]}.
