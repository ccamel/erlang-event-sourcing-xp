-module(es_kernel_sup).
-moduledoc """
The aggregate supervisor is significant and never replaced within this root.
Start the resolution subtree with its actual PID, including on every restart.
""".

-behaviour(supervisor).
-export([start_link/2, init/1]).

-spec start_link(es_kernel_instance:id(), es_kernel_config:t()) ->
    {ok, pid(), pid()} | {error, term()}.
start_link(Id, Config) ->
    maybe
        {ok, Root} ?= supervisor:start_link({local, ?MODULE}, ?MODULE, {Id, Config}),
        {ok, {_, Authority, supervisor, _}} = supervisor:which_child(Root, es_kernel_aggregate_sup),
        Resolution = #{
            id => es_kernel_resolution_sup,
            start => {es_kernel_resolution_sup, start_link, [Id, Authority, Config]},
            restart => permanent,
            shutdown => infinity,
            type => supervisor
        },
        case supervisor:start_child(Root, Resolution) of
            {ok, _} ->
                {ok, Root, Authority};
            {error, Reason} ->
                ok = gen_server:stop(Root),
                {error, Reason}
        end
    end.

-spec init({es_kernel_instance:id(), es_kernel_config:t()}) ->
    {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init({Id, Config}) ->
    Flags = #{
        strategy => one_for_one, auto_shutdown => any_significant, intensity => 10, period => 5
    },
    Authority = #{
        id => es_kernel_aggregate_sup,
        start => {es_kernel_aggregate_sup, start_link, []},
        restart => temporary,
        significant => true,
        shutdown => infinity,
        type => supervisor
    },
    {ok, {Flags, [Authority | snapshot_tasks(Id, Config)]}}.

snapshot_tasks(Id, #{store := #{snapshot_store := _}, max_snapshot_tasks := Limit}) ->
    [
        #{
            id => es_kernel_snapshot_tasks,
            start => {es_kernel_snapshot_tasks, start_link, [Id, Limit]},
            shutdown => brutal_kill
        }
    ];
snapshot_tasks(_, _) ->
    [].
