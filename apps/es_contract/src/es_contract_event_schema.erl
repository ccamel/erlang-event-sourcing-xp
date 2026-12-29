-module(es_contract_event_schema).
-moduledoc "Declare current versions and transform one historical payload at a time.".

-export_type([validation_error/0]).

-type validation_error() ::
    invalid_event
    | {unknown_event_type, es_contract_message:type()}
    | {unexpected_schema_version, es_contract_message:schema_id(),
        es_contract_message:schema_version()}.

-callback versions() ->
    #{es_contract_message:type() => es_contract_message:schema_version()}.

-callback upcast(es_contract_event:t()) ->
    {ok, es_contract_message:payload()} | {error, term()}.
