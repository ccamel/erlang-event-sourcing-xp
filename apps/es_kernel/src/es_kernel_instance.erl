-module(es_kernel_instance).
-moduledoc """
One retained descriptor per kernel start. Every holder shares a monotone
lifecycle cell. Only the serialized application callback publishes a new
descriptor or records retirement after proving termination of the cohort.
""".

-export([new/4, publish/1, lookup/0, current/0, id/1, root/1, aggregate_sup/1, store/1]).
-export([dispatch_timeout/1, lifecycle/1, close/1, retire/1, admit/2, check/1]).
-export_type([id/0, lifecycle/0, t/0, admission_error/0]).

-define(KEY, {?MODULE, instance}).
-define(OPEN, 0).
-define(CLOSED, 1).
-define(RETIRED, 2).

-type id() :: reference().
-type lifecycle() :: open | closed | retired.
-type admission_error() :: invalid_parent | authority_unavailable | kernel_closing.
-opaque t() :: #{
    id := id(),
    root := pid(),
    aggregate_sup := pid(),
    store := es_kernel_store:t(),
    dispatch_timeout := 1..4294967295,
    lifecycle := atomics:atomics_ref()
}.

-spec new(id(), pid(), pid(), es_kernel_config:t()) -> t().
new(Id, Root, Sup, #{store := Store, dispatch_timeout := Timeout}) ->
    #{
        id => Id,
        root => Root,
        aggregate_sup => Sup,
        store => Store,
        dispatch_timeout => Timeout,
        lifecycle => atomics:new(1, [{signed, false}])
    }.

-spec publish(t()) -> ok | {error, instance_not_retired | authority_unavailable | kernel_closing}.
publish(Instance) ->
    %% OTP serializes publishers. Never erase the predecessor between starts.
    maybe
        ok ?= check(Instance),
        case lookup() of
            none ->
                persistent_term:put(?KEY, Instance);
            {ok, Previous} ->
                case lifecycle(Previous) of
                    retired -> persistent_term:put(?KEY, Instance);
                    _ -> {error, instance_not_retired}
                end
        end
    end.

-spec lookup() -> none | {ok, t()}.
lookup() ->
    case persistent_term:get(?KEY, none) of
        none -> none;
        Instance -> {ok, Instance}
    end.

-spec current() -> {ok, t()} | {error, kernel_unavailable}.
current() ->
    maybe
        {ok, Instance} ?= lookup(),
        ok ?= check(Instance),
        {ok, Instance}
    else
        _ -> {error, kernel_unavailable}
    end.

-spec id(t()) -> id().
id(#{id := Id}) -> Id.

-spec root(t()) -> pid().
root(#{root := Root}) -> Root.

-spec aggregate_sup(t()) -> pid().
aggregate_sup(#{aggregate_sup := Sup}) -> Sup.

-spec store(t()) -> es_kernel_store:t().
store(#{store := Store}) -> Store.

-spec dispatch_timeout(t()) -> 1..4294967295.
dispatch_timeout(#{dispatch_timeout := Timeout}) -> Timeout.

-spec lifecycle(t()) -> lifecycle().
lifecycle(#{lifecycle := Cell}) ->
    case atomics:get(Cell, 1) of
        ?OPEN -> open;
        ?CLOSED -> closed;
        ?RETIRED -> retired
    end.

-spec close(t()) -> ok.
close(#{lifecycle := Cell}) ->
    _ = atomics:compare_exchange(Cell, 1, ?OPEN, ?CLOSED),
    ok.

-spec retire(t()) -> ok | {error, instance_open}.
retire(#{lifecycle := Cell}) ->
    case atomics:compare_exchange(Cell, 1, ?CLOSED, ?RETIRED) of
        ?OPEN -> {error, instance_open};
        ?RETIRED -> ok;
        ok -> ok
    end.

-spec admit(t(), es_contract_aggregate:identity()) -> ok | {error, admission_error()}.
admit(#{aggregate_sup := Sup} = Instance, _Identity) ->
    case process_info(self(), parent) of
        {parent, Sup} -> check(Instance);
        _ -> {error, invalid_parent}
    end.

%% Read the cell last: this observation orders binding/admission against close.
-spec check(t()) -> ok | {error, authority_unavailable | kernel_closing}.
check(#{root := Root, aggregate_sup := Sup} = Instance) ->
    case owns_name(Root, es_kernel_sup) andalso owns_name(Sup, es_kernel_aggregate_sup) of
        true ->
            case lifecycle(Instance) of
                open -> ok;
                _ -> {error, kernel_closing}
            end;
        false ->
            ok = close(Instance),
            {error, authority_unavailable}
    end.

owns_name(Pid, Name) ->
    whereis(Name) =:= Pid andalso is_process_alive(Pid).
