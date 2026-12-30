-module(es_kernel_app).
-moduledoc """
Application callback module for the event sourcing kernel.

Defines the entry point for starting and stopping the es_kernel application
within the Erlang/OTP application framework.
""".

-behaviour(application).

-export([start/2, stop/1, get_store_context/0, get_aggregate_opts/0]).

-doc """
Starts the es_kernel application.

This function is called by the application controller when starting
the es_kernel application. It starts the top-level supervisor.

- StartType is the start type (normal, takeover, or failover).
- StartArgs are application-specific start arguments.

Function returns `{ok, Pid}` where Pid is the supervisor process,
or `{error, Reason}` if startup fails.
""".
-spec start(StartType, StartArgs) -> {ok, Pid} | {error, Reason} when
    StartType :: application:start_type(),
    StartArgs :: term(),
    Pid :: pid(),
    Reason :: term().
start(_StartType, _StartArgs) ->
    es_kernel_sup:start_link().

-doc """
Stops the es_kernel application.

This function is called by the application controller when stopping
the es_kernel application.

- State is the application state returned by start/2.

Function returns `ok`.
""".
-spec stop(State) -> ok when State :: term().
stop(_State) ->
    ok.

-doc "Build a context from the configured event store and optional snapshot store.".
-spec get_store_context() -> es_kernel_store:t().
get_store_context() ->
    EventStore = get_env_or_crash(event_store),
    case application:get_env(es_kernel, snapshot_store) of
        undefined -> es_kernel_store:new(EventStore);
        {ok, SnapshotStore} -> es_kernel_store:new(EventStore, SnapshotStore)
    end.

-doc """
Retrieves aggregate options from the application environment.

Currently supports configuring `snapshot_interval`.
""".
-spec get_aggregate_opts() -> #{snapshot_interval := non_neg_integer()}.
get_aggregate_opts() ->
    #{snapshot_interval => get_non_neg_integer_env(snapshot_interval)}.

get_non_neg_integer_env(Key) ->
    Value = get_env_or_crash(Key),
    case Value of
        I when is_integer(I), I >= 0 ->
            I;
        Invalid ->
            error({badarg, {Key, Invalid}})
    end.

get_env_or_crash(Key) ->
    case application:get_env(es_kernel, Key) of
        {ok, Value} ->
            Value;
        undefined ->
            error({missing_env, {es_kernel, Key}})
    end.
