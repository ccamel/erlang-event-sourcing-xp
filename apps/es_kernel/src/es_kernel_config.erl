-module(es_kernel_config).
-moduledoc "Validate the kernel environment once, without calling storage backends.".

-export([load/0, aggregate_options/1]).
-export_type([t/0]).

-define(MAX_TIMEOUT, 4294967295).
-define(AGGREGATE_KEYS, [inactivity_timeout, snapshot_interval, snapshot_timeout]).
-define(STORE_KEYS, [event_store, snapshot_store]).

-type t() :: #{
    store := es_kernel_store:t(),
    aggregate_options := es_kernel_aggregate:options(),
    resolution_options := es_kernel_mgr_aggregate:resolution_options(),
    max_snapshot_tasks := pos_integer(),
    dispatch_timeout := 1..?MAX_TIMEOUT,
    drain_timeout := 1..?MAX_TIMEOUT,
    recovery_timeout := 1..?MAX_TIMEOUT
}.

-spec load() -> {ok, t()} | {error, {invalid_configuration, term()}}.
load() ->
    Env = maps:from_list(application:get_all_env(es_kernel)),
    maybe
        {ok, Store} ?= store(Env),
        {ok, Aggregate} ?= aggregate_options(maps:with(?AGGREGATE_KEYS, Env)),
        Policies = maps:without(?STORE_KEYS ++ ?AGGREGATE_KEYS, Env),
        {ok, Options} ?=
            options(Policies, #{
                resolution_timeout => 5000,
                max_waiters_per_resolution => 1024,
                max_pending_resolutions => 1024,
                max_snapshot_tasks => 16,
                dispatch_timeout => 5000,
                drain_timeout => 5000,
                recovery_timeout => 5000
            }),
        Keys = [dispatch_timeout, drain_timeout, recovery_timeout, max_snapshot_tasks],
        {ok, (maps:with(Keys, Options))#{
            store => Store,
            aggregate_options => Aggregate,
            resolution_options => maps:without(Keys, Options)
        }}
    else
        {error, Reason} -> {error, {invalid_configuration, Reason}}
    end.

-doc "Complete worker options. Only a worker may supply its own clock.".
-spec aggregate_options(term()) -> {ok, es_kernel_aggregate:options()} | {error, term()}.
aggregate_options(Options) when is_map(Options) ->
    options(Options, #{
        inactivity_timeout => 5000,
        snapshot_interval => 0,
        snapshot_timeout => 1000,
        now_fun => fun() -> erlang:system_time(millisecond) end
    });
aggregate_options(_) ->
    {error, not_a_map}.

options(Options, Defaults) ->
    maybe
        ok ?= validate(maps:to_list(Options), Defaults),
        {ok, maps:merge(Defaults, Options)}
    end.

validate([], _) ->
    ok;
validate([{Key, Value} | Rest], Defaults) when is_map_key(Key, Defaults) ->
    case valid(Key, Value) of
        true -> validate(Rest, Defaults);
        false -> {error, {invalid_option, Key, Value}}
    end;
validate([{Key, _} | _], _) ->
    {error, {unknown_option, Key}}.

valid(now_fun, Fun) ->
    is_function(Fun, 0);
valid(inactivity_timeout, Value) ->
    Value =:= infinity orelse (is_integer(Value) andalso Value >= 0 andalso Value =< ?MAX_TIMEOUT);
valid(snapshot_interval, Value) ->
    is_integer(Value) andalso Value >= 0;
valid(Key, Value) when
    Key =:= max_waiters_per_resolution; Key =:= max_pending_resolutions; Key =:= max_snapshot_tasks
->
    is_integer(Value) andalso Value > 0;
valid(_, Value) ->
    is_integer(Value) andalso Value > 0 andalso Value =< ?MAX_TIMEOUT.

store(#{event_store := EventStore} = Env) ->
    maybe
        ok ?= validate_store(event_store, EventStore, es_contract_event_store),
        store(EventStore, Env)
    end;
store(_) ->
    {error, {missing_option, event_store}}.

store(EventStore, #{snapshot_store := SnapshotStore}) ->
    maybe
        ok ?= validate_store(snapshot_store, SnapshotStore, es_contract_snapshot_store),
        {ok, es_kernel_store:new(EventStore, SnapshotStore)}
    end;
store(EventStore, _) ->
    {ok, es_kernel_store:new(EventStore)}.

validate_store(Key, Module, Behaviour) when is_atom(Module) ->
    case code:ensure_loaded(Module) of
        {module, Module} ->
            Required = Behaviour:behaviour_info(callbacks),
            case [{F, A} || {F, A} <- Required, not erlang:function_exported(Module, F, A)] of
                [] -> ok;
                Missing -> {error, {missing_callbacks, Key, Module, Missing}}
            end;
        {error, Reason} ->
            {error, {module_unavailable, Key, Module, Reason}}
    end;
validate_store(Key, Value, _) ->
    {error, {invalid_option, Key, Value}}.
