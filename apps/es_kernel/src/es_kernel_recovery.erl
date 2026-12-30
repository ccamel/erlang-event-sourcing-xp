-module(es_kernel_recovery).
-moduledoc """
Observational succession barrier. Only after the old authority is gone can a
complete iterator traversal cover its last possible child. Never act on a
candidate: even an unrelated process can match a reused parent PID.
""".

-export([await/2]).
-ifdef(TEST).
-export([inventory/2]).
-endif.
-export_type([failure/0]).

-type failure() :: authority_still_alive | inventory_incomplete | workers_still_pending.

-spec await(pid(), pos_integer()) -> ok | {error, failure()}.
await(Sup, Timeout) ->
    Deadline = es_kernel_deadline:new(Timeout),
    Monitor = monitor(process, Sup),
    receive
        {'DOWN', Monitor, process, Sup, _} ->
            case es_kernel_deadline:expired(Deadline) of
                true ->
                    {error, authority_still_alive};
                false ->
                    inventory(fun() -> scan(Sup, erlang:processes_iterator(), #{}) end, Deadline)
            end
    after es_kernel_deadline:remaining(Deadline) ->
        demonitor(Monitor, [flush]),
        {error, authority_still_alive}
    end.

inventory(Scan, Deadline) ->
    Owner = self(),
    Token = alias([reply]),
    {Helper, Ref} = spawn_monitor(fun() ->
        OwnerRef = monitor(process, Owner),
        Pending = Scan(),
        Token ! {Token, inventoried},
        wait_children(Pending, OwnerRef, Deadline)
    end),
    try
        observe(Helper, Ref, Token, Deadline, inventory_incomplete)
    after
        unalias(Token),
        receive
            {Token, inventoried} -> ok
        after 0 -> ok
        end
    end.

observe(Helper, Ref, Token, Deadline, Missing) ->
    receive
        {Token, inventoried} ->
            observe(Helper, Ref, Token, Deadline, workers_still_pending);
        {'DOWN', Ref, process, Helper, normal} when Missing =:= workers_still_pending ->
            case es_kernel_deadline:expired(Deadline) of
                true -> {error, Missing};
                false -> ok
            end;
        {'DOWN', Ref, process, Helper, workers_still_pending} ->
            {error, workers_still_pending};
        {'DOWN', Ref, process, Helper, _} ->
            {error, inventory_incomplete}
    after es_kernel_deadline:remaining(Deadline) ->
        exit(Helper, kill),
        demonitor(Ref, [flush]),
        {error, Missing}
    end.

scan(Sup, Iterator, Pending) ->
    case erlang:processes_next(Iterator) of
        none ->
            Pending;
        {Pid, Next} ->
            case process_info(Pid, parent) of
                {parent, Sup} -> scan(Sup, Next, Pending#{monitor(process, Pid) => Pid});
                {parent, _Other} -> scan(Sup, Next, Pending);
                undefined -> scan(Sup, Next, Pending)
            end
    end.

wait_children(Pending, _OwnerRef, _Deadline) when map_size(Pending) =:= 0 ->
    ok;
wait_children(Pending, OwnerRef, Deadline) ->
    receive
        {'DOWN', OwnerRef, process, _, _} ->
            exit(owner_down);
        {'DOWN', Ref, process, Pid, _} when is_map_key(Ref, Pending) ->
            #{Ref := Pid} = Pending,
            wait_children(maps:remove(Ref, Pending), OwnerRef, Deadline)
    after es_kernel_deadline:remaining(Deadline) ->
        exit(workers_still_pending)
    end.
