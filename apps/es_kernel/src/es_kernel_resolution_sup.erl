-module(es_kernel_resolution_sup).
-moduledoc "Restart command resolution independently of the execution cohort.".

-behaviour(supervisor).
-export([start_link/3, start_task/5, init/1]).

-spec start_link(es_kernel_instance:id(), pid(), es_kernel_config:t()) ->
    supervisor:startlink_ret().
start_link(Id, Authority, Config) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, {Id, Authority, Config}).

-spec start_task(
    pid(),
    es_kernel_instance:t(),
    es_contract_aggregate:identity(),
    es_kernel_aggregate:options(),
    integer()
) -> {ok, pid()} | {error, term()}.
start_task(Sup, Instance, Identity, Options, Expiry) ->
    %% Child IDs must remain distinct while a completed task is exiting.
    supervisor:start_child(Sup, #{
        id => make_ref(),
        start => {es_kernel_resolution, start_link, [self(), Instance, Identity, Options, Expiry]},
        restart => temporary,
        shutdown => brutal_kill
    }).

init({Id, Authority, Config}) ->
    Manager = #{
        id => es_kernel_mgr_aggregate,
        start => {es_kernel_mgr_aggregate, start_link, [Id, Authority, Config]},
        restart => permanent
    },
    {ok, {#{strategy => one_for_all, intensity => 10, period => 5}, [Manager]}}.
