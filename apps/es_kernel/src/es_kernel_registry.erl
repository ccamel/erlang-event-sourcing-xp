-module(es_kernel_registry).
-moduledoc "Atomic, VM-lifetime declarations. Readers never load a runtime or call a provider.".

-export([register/2, domain/1, event_schema/1]).

-export_type([registration/0, error/0]).

-type registration() :: #{
    domain => es_contract_domain:descriptor(),
    event_schema => module()
}.

-type error() ::
    invalid_registration
    | invalid_domain_descriptor
    | {domain_module_unavailable, module(), term()}
    | {missing_domain_callbacks, module(), [{atom(), arity()}]}
    | es_kernel_event_schema:config_error()
    | {registration_conflict, es_contract_aggregate:type()}
    | {unknown_aggregate_type, es_contract_aggregate:type()}
    | {domain_not_registered, es_contract_aggregate:type()}.

-spec register(es_contract_aggregate:type(), registration()) -> ok | {error, error()}.
register(Type, Registration) when is_atom(Type), is_map(Registration) ->
    case
        maps:without([domain, event_schema], Registration) =:= #{} andalso
            is_atom(maps:get(event_schema, Registration, undefined))
    of
        true ->
            Key = {?MODULE, Type},
            case persistent_term:get(Key, undefined) of
                undefined -> publish(Key, Registration);
                Entry -> compare(Type, Registration, Entry)
            end;
        false ->
            {error, invalid_registration}
    end;
register(_, _) ->
    {error, invalid_registration}.

publish({?MODULE, Type} = Key, Registration) ->
    maybe
        ok ?= validate_domain(Registration),
        {ok, Schema} ?= build_schema(Registration),
        Entry = #{registration => Registration, schema => Schema},
        try
            persistent_term:put_new(Key, Entry)
        catch
            %% A concurrent declaration won after our initial lookup.
            error:badarg -> compare(Type, Registration, persistent_term:get(Key))
        end
    end.

compare(_, Registration, #{registration := Registration}) -> ok;
compare(Type, _, _) -> {error, {registration_conflict, Type}}.

-spec domain(es_contract_aggregate:type()) ->
    {ok, es_contract_domain:descriptor()}
    | {error, {unknown_aggregate_type | domain_not_registered, es_contract_aggregate:type()}}.
domain(Type) ->
    case persistent_term:get({?MODULE, Type}, undefined) of
        #{registration := #{domain := Domain}} -> {ok, Domain};
        undefined -> {error, {unknown_aggregate_type, Type}};
        _ -> {error, {domain_not_registered, Type}}
    end.

-spec event_schema(es_contract_aggregate:type()) ->
    {ok, es_kernel_event_schema:t()}
    | {error, {unknown_aggregate_type, es_contract_aggregate:type()}}.
event_schema(Type) ->
    case persistent_term:get({?MODULE, Type}, undefined) of
        #{schema := Schema} -> {ok, Schema};
        undefined -> {error, {unknown_aggregate_type, Type}}
    end.

build_schema(#{event_schema := Provider}) -> es_kernel_event_schema:new(Provider);
build_schema(_) -> {ok, es_kernel_event_schema:new()}.

validate_domain(#{domain := #{runtime := erlang, module := Module} = Domain}) when
    is_atom(Module), map_size(Domain) =:= 2
->
    validate_module(Module, es_contract_aggregate);
validate_domain(#{domain := #{runtime := Runtime}}) when is_atom(Runtime), Runtime =/= erlang ->
    validate_module(Runtime, es_contract_domain);
validate_domain(#{domain := _}) ->
    {error, invalid_domain_descriptor};
validate_domain(_) ->
    ok.

validate_module(Module, Behaviour) ->
    case code:ensure_loaded(Module) of
        {module, Module} ->
            Required =
                Behaviour:behaviour_info(callbacks) -- Behaviour:behaviour_info(optional_callbacks),
            case [{F, A} || {F, A} <- Required, not erlang:function_exported(Module, F, A)] of
                [] -> ok;
                Missing -> {error, {missing_domain_callbacks, Module, Missing}}
            end;
        {error, Reason} ->
            {error, {domain_module_unavailable, Module, Reason}}
    end.
