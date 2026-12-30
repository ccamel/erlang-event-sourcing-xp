-module(es_kernel).
-moduledoc """
Synchronous command dispatch in the caller's process. Resolution returns an
address, not a reservation. The caller transmits directly to that activation
and only renews the address on proof that execution did not start.
""".

-export([dispatch/1, dispatch/2]).
-export_type([dispatch_timeout/0, dispatch_options/0]).

-type dispatch_timeout() :: 0..4294967295 | infinity.
-type dispatch_options() :: #{timeout => dispatch_timeout()}.

-doc "Equivalent to `dispatch(Envelope, #{})` using the instance's finite default timeout.".
-spec dispatch(es_contract_command_envelope:t()) -> es_contract_command_outcome:t().
dispatch(Envelope) -> dispatch(Envelope, #{}).

-doc """
Submit a command with one timeout in milliseconds, including validation,
resolution and any renewal. Zero expires before resolution; `infinity` removes
only the caller's limit. A timeout after sending does not cancel execution.

Only `data` reaches the domain. A retry of a published intent returns
`already_committed` before checking `expected_revision`. Neither no-ops nor
rejections record the ID. `{committed, Revision}` confirms publication, not
completed materialization. On `unknown`, keep the original envelope for any
explicit retry: the command may already have committed.
""".
-spec dispatch(es_contract_command_envelope:t(), dispatch_options()) ->
    es_contract_command_outcome:t().
dispatch(Envelope, Options) ->
    StartedAt = erlang:monotonic_time(millisecond),
    case validate_options(Options) of
        ok -> bind(Envelope, Options, StartedAt);
        {error, Reason} -> {failed, {invalid_dispatch_options, Reason}}
    end.

validate_options(Options) when not is_map(Options) -> {error, not_a_map};
validate_options(Options) when map_size(Options) =:= 0 -> ok;
validate_options(#{timeout := T} = Options) when map_size(Options) =:= 1 ->
    case T =:= infinity orelse (is_integer(T) andalso T >= 0 andalso T =< 4294967295) of
        true -> ok;
        false -> {error, {invalid_timeout, T}}
    end;
validate_options(Options) ->
    {Key, _, _} = maps:next(maps:iterator(maps:remove(timeout, Options))),
    {error, {unknown_option, Key}}.

bind(Envelope, Options, StartedAt) ->
    case es_contract_command_envelope:validate(Envelope) of
        ok ->
            case es_kernel_instance:current() of
                {ok, Instance} ->
                    Timeout =
                        case Options of
                            #{timeout := T} -> T;
                            #{} -> es_kernel_instance:dispatch_timeout(Instance)
                        end,
                    Deadline = es_kernel_deadline:new(StartedAt, Timeout),
                    deliver(es_kernel_instance:id(Instance), Envelope, Deadline);
                {error, Reason} ->
                    {failed, Reason}
            end;
        {error, Reason} ->
            {failed, {invalid_command_envelope, Reason}}
    end.

deliver(Id, #{headers := #{aggregate := Identity}} = Envelope, Deadline) ->
    maybe
        false ?= es_kernel_deadline:expired(Deadline),
        {ok, Incarnation} ?= es_kernel_mgr_aggregate:resolve(Id, Identity, Deadline),
        case es_kernel_incarnation:execute(Incarnation, Envelope, Deadline) of
            {ok, Outcome} -> Outcome;
            retired -> deliver(Id, Envelope, Deadline);
            {error, Failure} -> {unknown, {transmission, Failure}}
        end
    else
        true -> {failed, interaction_timeout};
        {error, interaction_timeout} -> {failed, interaction_timeout};
        {error, Reason} -> {failed, {resolution_failed, Reason}}
    end.
