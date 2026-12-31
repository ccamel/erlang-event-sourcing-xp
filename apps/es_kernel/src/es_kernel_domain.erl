-module(es_kernel_domain).
-moduledoc """
Executes event-sourced domain callbacks through their registered runtime.

Native Erlang domains implement `es_contract_aggregate`; other runtime modules
implement `es_contract_domain` and own the rest of their descriptor.
The kernel remains responsible for persistence, replay, snapshots, and process
lifecycle.
""".

-export([init/1, handle_command/3, apply_event/3, has_snapshot_version/1, snapshot_version/1]).

-spec init(es_contract_domain:descriptor()) ->
    es_contract_domain:result(es_contract_aggregate:state()).
init(#{runtime := erlang, module := Module}) ->
    {ok, Module:init()};
init(#{runtime := Runtime} = Domain) ->
    Runtime:init(Domain).

-spec handle_command(
    es_contract_domain:descriptor(),
    es_contract_command:t(),
    es_contract_aggregate:state()
) -> es_contract_domain:result(es_contract_aggregate:decision()).
handle_command(#{runtime := erlang, module := Module}, Command, State) ->
    {ok, Module:handle_command(Command, State)};
handle_command(#{runtime := Runtime} = Domain, Command, State) ->
    Runtime:handle_command(Domain, Command, State).

-spec apply_event(
    es_contract_domain:descriptor(),
    es_contract_event:t(),
    es_contract_aggregate:state()
) -> es_contract_domain:result(es_contract_aggregate:state()).
apply_event(#{runtime := erlang, module := Module}, Event, State) ->
    {ok, Module:apply_event(Event, State)};
apply_event(#{runtime := Runtime} = Domain, Event, State) ->
    Runtime:apply_event(Domain, Event, State).

-spec has_snapshot_version(es_contract_domain:descriptor()) -> boolean().
has_snapshot_version(#{runtime := erlang, module := Module}) ->
    erlang:function_exported(Module, snapshot_version, 0);
has_snapshot_version(#{runtime := Runtime}) ->
    erlang:function_exported(Runtime, snapshot_version, 1).

-spec snapshot_version(es_contract_domain:descriptor()) ->
    undefined | es_contract_domain:result(es_contract_snapshot:version()).
snapshot_version(#{runtime := Runtime} = Domain) ->
    case has_snapshot_version(Domain) of
        false ->
            undefined;
        true when Runtime =:= erlang ->
            #{module := Module} = Domain,
            {ok, Module:snapshot_version()};
        true ->
            Runtime:snapshot_version(Domain)
    end.
