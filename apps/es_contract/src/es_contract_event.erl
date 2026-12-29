-module(es_contract_event).
-moduledoc "A versioned domain fact. Its identity and provenance belong to the envelope.".

-export([new/3]).
-export_type([t/0, t/3]).

-type t(Type, Version, Payload) ::
    es_contract_message:t(Type, Version, Payload).
-type t() :: es_contract_message:t().

-spec new(Type, Version, Payload) -> t(Type, Version, Payload) when
    Type :: es_contract_message:type(),
    Version :: es_contract_message:schema_version(),
    Payload :: es_contract_message:payload().
new(Type, Version, Payload) ->
    es_contract_message:new(Type, Version, Payload).
