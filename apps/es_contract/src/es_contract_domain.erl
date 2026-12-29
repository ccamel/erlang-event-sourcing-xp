-module(es_contract_domain).
-moduledoc "An external runtime reports execution failures separately from domain decisions.".

-export_type([descriptor/0, failure/0, result/1]).

-type descriptor() ::
    #{runtime := erlang, module := module()}
    | #{runtime := module(), term() => term()}.

-type failure() ::
    timeout
    | {resource_exhausted, Resource :: term()}
    | {execution_failed, Reason :: term()}
    | {invalid_result, Reason :: term()}.

-type result(T) :: {ok, T} | {error, failure()}.

-callback init(descriptor()) ->
    result(es_contract_aggregate:state()).

-callback handle_command(
    descriptor(),
    es_contract_command:t(),
    es_contract_aggregate:state()
) -> result(es_contract_aggregate:decision()).

-callback apply_event(
    descriptor(),
    es_contract_event:t(),
    es_contract_aggregate:state()
) -> result(es_contract_aggregate:state()).

-callback snapshot_version(descriptor()) ->
    result(es_contract_snapshot:version()).

-optional_callbacks([snapshot_version/1]).
