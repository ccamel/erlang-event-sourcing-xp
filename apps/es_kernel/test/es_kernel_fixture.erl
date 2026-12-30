-module(es_kernel_fixture).

-export([start/2, stop/1, worker/2, store/0]).

%% Own a fresh kernel, not the stores or the VM-lifetime domain registry.
start(Store, Options) ->
    _ = application:load(es_kernel),
    Settings = maps:merge(Store, Options),
    Keys = lists:usort([snapshot_store | maps:keys(Settings)]),
    Previous = [{Key, application:get_env(es_kernel, Key)} || Key <- Keys],
    ok = application:unset_env(es_kernel, snapshot_store),
    maps:foreach(fun(Key, Value) -> ok = application:set_env(es_kernel, Key, Value) end, Settings),
    try
        {ok, Started} = application:ensure_all_started(es_kernel),
        true = lists:member(es_kernel, Started),
        {Started, Previous}
    catch
        Class:Reason:Stack ->
            restore(Previous),
            erlang:raise(Class, Reason, Stack)
    end.

stop({Started, Previous}) ->
    lists:foreach(fun application:stop/1, lists:reverse(Started)),
    restore(Previous).

restore(Previous) ->
    lists:foreach(
        fun
            ({Key, {ok, Value}}) -> application:set_env(es_kernel, Key, Value);
            ({Key, undefined}) -> application:unset_env(es_kernel, Key)
        end,
        Previous
    ).

worker(Identity, Options) ->
    {ok, Instance} = es_kernel_instance:current(),
    maybe
        Deadline = es_kernel_deadline:new(60000),
        {ok, _} ?= es_kernel_aggregate_sup:ensure(Instance, Identity, Options, Deadline),
        Sup = es_kernel_instance:aggregate_sup(Instance),
        {ok, {Identity, Pid, worker, _}} ?= supervisor:which_child(Sup, Identity),
        {ok, Pid}
    end.

store() ->
    {ok, Instance} = es_kernel_instance:current(),
    es_kernel_instance:store(Instance).
