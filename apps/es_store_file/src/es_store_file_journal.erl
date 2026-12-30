-module(es_store_file_journal).
-moduledoc false.

-include_lib("kernel/include/file.hrl").

-export([open/1, read/2, append/5, encode/1, verify/2, temporary_path/1]).
-export_type([journal/0]).

-type entry() :: {es_contract_event_store:position(), es_contract_event_envelope:t()}.
-record(log, {
    path :: string(),
    service :: pid(),
    pending :: atomics:atomics_ref(),
    bytes = <<>> :: binary(),
    entries = [] :: [entry()],
    heads = #{} :: map(),
    commands = #{} :: map(),
    next = 0 :: non_neg_integer()
}).
-opaque journal() :: #log{}.

-define(FENCE, {?MODULE, rename}).
-define(CORRUPT(Reason), {error, {corrupted_event, Reason}}).
-define(FAILURE(Reason), {error, {storage_failure, Reason}}).

-ifdef(TEST).
-define(BARRIER(Point), (application:get_env(es_store_file, barrier, fun(_) -> ok end))(Point)).
-else.
-define(BARRIER(Point), ok).
-endif.

-spec open(string()) -> {ok, journal()} | {error, term()}.
open(Root) ->
    Path = filename:join(Root, "event_log.dat"),
    maybe
        ok ?= recover(persistent_term:get(?FENCE, undefined)),
        ok ?= reject_split_journal(Root),
        ok ?= ensure_canonical(Path),
        {ok, Bytes} ?= file:read_file(Path),
        {ok, Entries} ?= consult(Path),
        Service = whereis(file_server_2),
        Pending = atomics:new(1, [{signed, false}]),
        Log = #log{
            path = Path, service = Service, pending = Pending, bytes = Bytes, entries = Entries
        },
        {ok, Validated} ?= index(Entries, undefined, Log),
        persistent_term:put(?FENCE, {Path, Service, Pending}),
        ok = ?BARRIER(opened),
        {ok, Validated}
    end.

%% file:rename/2 is a synchronous call to OTP's local file_server_2, but
%% killing its client does not cancel a queued rename. Revoke the unique
%% source on that SAME serial server. Either rename already consumed it,
%% or deletion prevents it from ever publishing. A different server cannot
%% certify completion. Never clear this witness in terminate/3 or stop/0.
recover(undefined) ->
    ok;
recover({Path, Service, Pending}) ->
    case atomics:get(Pending, 1) of
        0 ->
            ok;
        Ticket ->
            ok = ?BARRIER(recovering),
            case whereis(file_server_2) of
                Service when is_pid(Service) ->
                    Result = file:delete(temporary_path(Path, Ticket)),
                    case {Result, whereis(file_server_2)} of
                        {ok, Service} -> ok;
                        {{error, enoent}, Service} -> ok;
                        _ -> ?FAILURE(unresolved_rename)
                    end;
                _ ->
                    ?FAILURE(unresolved_rename)
            end
    end.

ensure_canonical(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular}} ->
            ok;
        {ok, _} ->
            ?CORRUPT(invalid_journal);
        {error, enoent} ->
            maybe
                ok ?= filelib:ensure_dir(Path),
                file:write_file(Path, <<>>, [exclusive])
            end;
        Error ->
            Error
    end.

reject_split_journal(Root) ->
    case file:read_link_info(filename:join(Root, "global_index.dat")) of
        {ok, _} -> ?CORRUPT(legacy_split_journal);
        {error, enoent} -> reject_split_events(filename:join(Root, "events"));
        Error -> Error
    end.

reject_split_events(Dir) ->
    case file:list_dir_all(Dir) of
        {ok, Names} ->
            case
                lists:any(
                    fun(Name) -> lists:member(filename:extension(Name), [".log", <<".log">>]) end,
                    Names
                )
            of
                true -> ?CORRUPT(legacy_split_journal);
                false -> ok
            end;
        {error, enoent} ->
            ok;
        Error ->
            Error
    end.

consult(Path) ->
    case file:consult(Path) of
        {error, {_, _, _}} -> ?CORRUPT(invalid_journal);
        Result -> Result
    end.

%% Do not trust a cached prefix if the file disappeared or was damaged.
%% The exclusive owner is the only supported writer, including during open.
check(#log{path = Path, bytes = Bytes} = Log) ->
    maybe
        ok ?= reject_split_journal(filename:dirname(Path)),
        case file:read_file(Path) of
            {ok, Bytes} ->
                ok;
            {ok, _} ->
                maybe
                    {ok, Entries} ?= consult(Path),
                    {ok, _} ?=
                        index(Entries, undefined, Log#log{next = 0, heads = #{}, commands = #{}}),
                    ?CORRUPT(journal_changed)
                end;
            Error ->
                Error
        end
    end.

%% A command may span consecutive rows, but cannot resume after another
%% batch, even if that intervening batch belongs to another stream.
index([], _, Log) ->
    {ok, Log};
index([{Pos, E} | Rest], Previous, #log{next = Next, heads = Heads, commands = Commands} = Log) when
    is_integer(Pos), Pos >= Next
->
    case es_contract_event_envelope:validate(E) of
        ok ->
            #{headers := #{stream_id := S, sequence := Seq, command_id := Id}} = E,
            Key = {S, Id},
            case maps:get(S, Heads, 0) + 1 of
                Expected when Expected =/= Seq ->
                    ?CORRUPT(invalid_sequence);
                Seq when Key =/= Previous, is_map_key(Key, Commands) ->
                    ?CORRUPT(duplicate_command);
                Seq ->
                    index(Rest, Key, Log#log{
                        next = Pos + 1, heads = Heads#{S => Seq}, commands = Commands#{Key => true}
                    })
            end;
        {error, _} ->
            ?CORRUPT(invalid_event_envelope)
    end;
index(_, _, _) ->
    ?CORRUPT(invalid_journal).

-spec read(journal(), term()) -> ok | {ok, term()} | {error, term()}.
read(Log, Request) ->
    case check(Log) of
        ok -> query(Request, Log);
        ?CORRUPT(_) = Error -> Error;
        {error, Reason} -> ?FAILURE(Reason)
    end.

query(validate, _) -> ok;
query({head, Stream}, Log) -> {ok, maps:get(Stream, Log#log.heads, 0)};
query(global_head, #log{next = 0}) -> {ok, empty};
query(global_head, Log) -> {ok, Log#log.next - 1};
query({committed, Stream, Id}, Log) -> {ok, maps:is_key({Stream, Id}, Log#log.commands)};
query({page, Scope, Range, Limit}, Log) -> {ok, page(Log#log.entries, Scope, Range, Limit)}.

page([], _, _, _) ->
    [];
page(_, _, _, 0) ->
    [];
page([{Pos, _} = Entry | Rest], global, Range, Limit) ->
    take(Pos, Entry, Rest, global, Range, Limit);
page(
    [{_, #{headers := #{stream_id := Stream, sequence := Seq}} = Event} | Rest],
    {stream, Stream} = Scope,
    Range,
    Limit
) ->
    take(Seq, Event, Rest, Scope, Range, Limit);
page([_ | Rest], Scope, Range, Limit) ->
    page(Rest, Scope, Range, Limit).

take(N, _, _, _, {_, To}, _) when N >= To ->
    [];
take(N, _, Rest, Scope, {From, _} = Range, Limit) when N < From ->
    page(Rest, Scope, Range, Limit);
take(_, Item, Rest, Scope, Range, Limit) ->
    [Item | page(Rest, Scope, Range, decrement(Limit))].

decrement(infinity) -> infinity;
decrement(N) -> N - 1.

-spec append(
    journal(),
    es_contract_stream:id(),
    non_neg_integer(),
    es_contract_command_envelope:id() | undefined,
    [es_contract_event_envelope:t()]
) ->
    {ok, journal()} | {error, term()}.
append(#log{heads = Heads, commands = Commands} = Log, S, Expected, Id, Events) ->
    case check(Log) of
        {error, Reason} ->
            ?FAILURE(Reason);
        ok when Id =/= undefined, is_map_key({S, Id}, Commands) ->
            {error, command_already_committed};
        ok ->
            case maps:get(S, Heads, 0) of
                Expected when Events =:= [] -> {ok, Log};
                Expected ->
                    N = length(Events),
                    Updated = Log#log{
                        heads = Heads#{S => Expected + N},
                        commands = Commands#{{S, Id} => true},
                        next = Log#log.next + N
                    },
                    replace(Updated, lists:enumerate(Log#log.next, Events));
                Actual ->
                    {error, {wrong_expected_revision, Expected, Actual}}
            end
    end.

%% The prefix was validated at open or at its last successful replacement.
replace(#log{path = Path, bytes = Prefix, entries = Entries} = Log, Batch) ->
    case open_temporary(Path) of
        {ok, Device, Ticket, Tmp} ->
            All = Entries ++ Batch,
            Bytes = iolist_to_binary([Prefix, separator(Prefix), [encode(E) || E <- Batch]]),
            Result =
                maybe
                    ok ?= write_sync_close(Device, Bytes),
                    ok ?= verify(Tmp, All),
                    publish(Log, Ticket, Tmp)
                end,
            case Result of
                ok ->
                    {ok, Log#log{bytes = Bytes, entries = All}};
                {error, Reason} ->
                    _ = file:delete(Tmp),
                    ?FAILURE(Reason)
            end;
        {error, Reason} ->
            ?FAILURE(Reason)
    end.

open_temporary(Path) ->
    Ticket = erlang:unique_integer([positive, monotonic]),
    Tmp = temporary_path(Path, Ticket),
    case file:open(Tmp, [write, raw, binary, exclusive]) of
        {ok, Device} -> {ok, Device, Ticket, Tmp};
        {error, eexist} -> open_temporary(Path);
        Error -> Error
    end.

separator(<<>>) ->
    [];
separator(Bytes) ->
    case binary:last(Bytes) of
        $\n -> [];
        _ -> $\n
    end.

write_sync_close(Device, Bytes) ->
    Result =
        maybe
            ok ?= file:write(Device, Bytes),
            ok = ?BARRIER(before_sync),
            ok ?= file:sync(Device),
            ?BARRIER(after_sync)
        end,
    Close = file:close(Device),
    case Result of
        ok -> Close;
        Error -> Error
    end.

publish(#log{path = Path, service = Service, pending = Pending}, Ticket, Tmp) ->
    case whereis(file_server_2) of
        Service when is_pid(Service) ->
            ok = atomics:put(Pending, 1, Ticket),
            ok = ?BARRIER(before_rename),
            Result = file:rename(Tmp, Path),
            ok = atomics:put(Pending, 1, 0),
            ok = ?BARRIER(after_rename),
            Result;
        _ ->
            {error, file_service_changed}
    end.

-spec encode(term()) -> binary().
encode(Term) ->
    unicode:characters_to_binary(io_lib:format("~0p.~n", [Term])).

-spec verify(string(), [term()]) -> ok | {error, term()}.
verify(Path, Terms) ->
    case file:consult(Path) of
        {ok, Terms} -> ok;
        {error, Reason} when is_atom(Reason) -> {error, Reason};
        _ -> {error, {encoding_failed, non_roundtrippable_term}}
    end.

-spec temporary_path(string()) -> string().
temporary_path(Path) ->
    temporary_path(Path, erlang:unique_integer([positive, monotonic])).

temporary_path(Path, Ticket) ->
    Path ++ ".tmp." ++ integer_to_list(Ticket).
