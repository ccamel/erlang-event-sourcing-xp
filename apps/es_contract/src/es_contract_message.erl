-module(es_contract_message).
-moduledoc "A versioned domain message. Only the domain interprets the payload.".

-export([new/3, schema_id/1, validate/1]).
-export_type([type/0, schema_version/0, schema_id/0, payload/0, t/0, t/3, validation_error/0]).

-type type() :: atom() | binary().
-type schema_version() :: pos_integer().
-type schema_id() :: {type(), schema_version()}.
-type payload() :: term().
-type t(Type, Version, Payload) :: #{
    type := Type,
    schema_version := Version,
    payload := Payload
}.
-type t() :: t(type(), schema_version(), payload()).

-spec new(Type, Version, Payload) -> t(Type, Version, Payload) when
    Type :: type(), Version :: schema_version(), Payload :: payload().
new(Type, Version, Payload) when
    (is_atom(Type) orelse is_binary(Type)) andalso is_integer(Version) andalso Version > 0
->
    #{type => Type, schema_version => Version, payload => Payload}.

-spec schema_id(t()) -> schema_id().
schema_id(#{type := Type, schema_version := Version}) ->
    {Type, Version}.

-type validation_error() :: invalid_message_type | invalid_schema_version | invalid_message_fields.

-spec validate(term()) -> ok | {error, validation_error()}.
validate(#{type := Type, schema_version := Version, payload := _} = Message) when
    map_size(Message) =:= 3 andalso
        (is_atom(Type) orelse is_binary(Type)) andalso
        is_integer(Version) andalso
        Version > 0
->
    ok;
validate(#{schema_version := Version}) when not is_integer(Version) orelse Version < 1 ->
    {error, invalid_schema_version};
validate(#{type := Type}) when not is_atom(Type) andalso not is_binary(Type) ->
    {error, invalid_message_type};
validate(_) ->
    {error, invalid_message_fields}.
