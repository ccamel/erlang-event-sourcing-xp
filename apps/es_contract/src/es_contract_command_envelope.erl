-module(es_contract_command_envelope).
-moduledoc """
A command addressed to one aggregate. Reuse the complete envelope on retry.
Omit `expected_revision` for no precondition; zero requires an empty stream.
""".

-export([new/2, new/3, validate/1]).
-export_type([id/0, headers/0, options/0, t/0, t/1, t/2]).

-type id() :: <<_:128>>.
-type headers() :: #{
    id := id(),
    aggregate := es_contract_aggregate:identity(),
    expected_revision => es_contract_aggregate:revision()
}.
-type options() :: #{
    id => id(),
    expected_revision => es_contract_aggregate:revision(),
    metadata => es_contract_envelope:metadata()
}.
-type t(Metadata, Command) :: es_contract_envelope:t(headers(), Metadata, Command).
-type t(Command) :: es_contract_envelope:t(headers(), Command).
-type t() :: t(es_contract_command:t()).

-spec new(es_contract_aggregate:identity(), es_contract_command:t()) -> t().
new(Aggregate, Command) ->
    new(Aggregate, Command, #{}).

-doc "Generate a random 128-bit ID only if the caller did not supply one.".
-spec new(es_contract_aggregate:identity(), es_contract_command:t(), options()) -> t().
new(Aggregate, Command, Options) when is_map(Options), not is_map_key(aggregate, Options) ->
    Headers = maps:remove(metadata, Options),
    Id =
        case Headers of
            #{id := Supplied} -> Supplied;
            _ -> crypto:strong_rand_bytes(16)
        end,
    Envelope = #{
        headers => Headers#{aggregate => Aggregate, id => Id},
        metadata => maps:get(metadata, Options, #{}),
        data => Command
    },
    case validate(Envelope) of
        ok -> Envelope;
        {error, Reason} -> error({invalid_command_envelope, Reason})
    end;
new(_, _, _) ->
    error({invalid_command_envelope, invalid_options}).

-type validation_error() ::
    invalid_envelope_fields
    | invalid_headers
    | invalid_header_fields
    | invalid_expected_revision
    | invalid_metadata
    | invalid_metadata_key
    | es_contract_message:validation_error().

-doc "Check the complete submission without interpreting its payload or resolving its target.".
-spec validate(term()) -> ok | {error, validation_error()}.
validate(#{headers := Headers, metadata := Metadata, data := Data} = Envelope) when
    map_size(Envelope) =:= 3
->
    maybe
        ok ?= validate_headers(Headers),
        ok ?= validate_metadata(Metadata),
        es_contract_message:validate(Data)
    end;
validate(_) ->
    {error, invalid_envelope_fields}.

validate_headers(#{id := <<_:128>>, aggregate := {Type, _}} = Headers) when is_atom(Type) ->
    case Headers of
        _ when map_size(Headers) =:= 2 ->
            ok;
        #{expected_revision := N} when map_size(Headers) =:= 3 ->
            validate_revision(N);
        _ ->
            {error, invalid_header_fields}
    end;
validate_headers(_) ->
    {error, invalid_headers}.

validate_revision(N) when is_integer(N), N >= 0 -> ok;
validate_revision(_) -> {error, invalid_expected_revision}.

validate_metadata(Metadata) when is_map(Metadata) ->
    maps:fold(
        fun
            (Key, _, Acc) when is_atom(Key); is_binary(Key) -> Acc;
            (_, _, _) -> {error, invalid_metadata_key}
        end,
        ok,
        Metadata
    );
validate_metadata(_) ->
    {error, invalid_metadata}.
