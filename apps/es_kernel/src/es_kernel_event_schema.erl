-module(es_kernel_event_schema).
-moduledoc "Validate current emissions and normalize historical messages using a frozen catalogue.".

-export([new/0, new/1, current_version/2, validate/2, normalize/2]).

-export_type([t/0, config_error/0, error/0]).

-type versions() :: #{
    es_contract_message:type() => es_contract_message:schema_version()
}.

-opaque t() :: v1_only | #{provider := module(), versions := versions()}.

-type config_error() ::
    {schema_not_found, module(), term()}
    | {invalid_schema_provider, module(), term()}.

-type error() ::
    es_contract_event_schema:validation_error()
    | {unsupported_schema_version, es_contract_message:schema_id(),
        es_contract_message:schema_version()}
    | {invalid_schema_transition, es_contract_message:schema_id()}
    | {upcast_failed, es_contract_message:schema_id(), term()}.

-spec new() -> t().
new() -> v1_only.

-spec new(module()) -> {ok, t()} | {error, config_error()}.
new(Provider) ->
    case code:ensure_loaded(Provider) of
        {module, Provider} ->
            Required = es_contract_event_schema:behaviour_info(callbacks),
            case [{F, A} || {F, A} <- Required, not erlang:function_exported(Provider, F, A)] of
                [] ->
                    load_versions(Provider);
                Missing ->
                    {error, {invalid_schema_provider, Provider, {missing_callbacks, Missing}}}
            end;
        {error, Reason} ->
            {error, {schema_not_found, Provider, Reason}}
    end.

load_versions(Provider) ->
    try Provider:versions() of
        Versions when is_map(Versions) ->
            case
                lists:all(
                    fun({Type, V}) ->
                        (is_atom(Type) orelse is_binary(Type)) andalso is_integer(V) andalso V > 0
                    end,
                    maps:to_list(Versions)
                )
            of
                true -> {ok, #{provider => Provider, versions => Versions}};
                false -> {error, {invalid_schema_provider, Provider, invalid_versions}}
            end;
        _ ->
            {error, {invalid_schema_provider, Provider, invalid_versions}}
    catch
        Class:Reason -> {error, {invalid_schema_provider, Provider, {Class, Reason}}}
    end.

-spec current_version(t(), es_contract_message:type()) ->
    {ok, es_contract_message:schema_version()}
    | {error, {unknown_event_type, es_contract_message:type()}}.
current_version(v1_only, _) ->
    {ok, 1};
current_version(#{versions := Versions}, Type) ->
    case Versions of
        #{Type := Version} -> {ok, Version};
        _ -> {error, {unknown_event_type, Type}}
    end.

resolve(Schema, Event) ->
    case es_contract_message:validate(Event) of
        ok -> current_version(Schema, maps:get(type, Event));
        {error, _} -> {error, invalid_event}
    end.

-spec validate(t(), term()) -> ok | {error, es_contract_event_schema:validation_error()}.
validate(Schema, Event) ->
    case resolve(Schema, Event) of
        {ok, V} when map_get(schema_version, Event) =:= V -> ok;
        {ok, V} -> {error, {unexpected_schema_version, es_contract_message:schema_id(Event), V}};
        {error, _} = Error -> Error
    end.

-spec normalize(t(), term()) -> {ok, es_contract_event:t()} | {error, error()}.
normalize(Schema, Event) ->
    maybe
        {ok, Current} ?= resolve(Schema, Event),
        advance(Schema, Event, Current)
    end.

advance(_, #{schema_version := Current} = Event, Current) ->
    {ok, Event};
advance(_, #{schema_version := V} = Event, Current) when V > Current ->
    {error, {unsupported_schema_version, es_contract_message:schema_id(Event), Current}};
advance(#{provider := Provider} = Schema, #{schema_version := V} = Event, Current) ->
    case Provider:upcast(Event) of
        {ok, Payload} ->
            advance(Schema, Event#{schema_version := V + 1, payload := Payload}, Current);
        {error, Reason} ->
            {error, {upcast_failed, es_contract_message:schema_id(Event), Reason}};
        _ ->
            {error, {invalid_schema_transition, es_contract_message:schema_id(Event)}}
    end.
