-module(es_store_file).
-moduledoc """
Pedagogical file-based implementation of the event and snapshot store.

The canonical `event_log.dat` holds one `{Position, Envelope}` Erlang term
per line. Use stable values that round-trip through UTF-8 term text, not
process-local identifiers or executable state. Appends verify the replacement
before publishing it. Both folds return the original versioned envelopes.
A legacy split log or an incompatible record blocks opening, reading and
appending; conversion, if needed, is an offline operation.

Snapshots live separately under `snapshots/`, one file per stream named by a
digest of the exact stream ID, replaced atomically and verified like the log.
""".

-behaviour(es_contract_event_store).
-behaviour(es_contract_snapshot_store).

-export([
    start/0,
    stop/0,
    fold/4,
    fold_all/3,
    append/3,
    store/1,
    load_latest/2
]).

-export_type([
    event/0, stream_id/0, sequence/0, revision/0, timestamp/0, snapshot/0, snapshot_data/0
]).

-type stream_id() :: es_contract_stream:id().
-type sequence() :: es_contract_stream:sequence().
-type revision() :: es_contract_aggregate:revision().
-type timestamp() :: es_contract_envelope:timestamp().
-type event() :: es_contract_event_envelope:t().
-type snapshot() :: es_contract_snapshot:t().
-type snapshot_data() :: es_contract_aggregate:state().

-type position() :: es_contract_event_store:position().
-type journal_entry() :: {position(), event()}.
-type revisions() :: #{stream_id() => revision()}.
-type journal_error() :: atom() | {corrupted_event, atom()}.

-define(DEFAULT_ROOT_DIR, "./data/store").
-define(EVENTS_SUBDIR, "events").
-define(SNAPSHOTS_SUBDIR, "snapshots").
-define(EVENT_EXT, ".log").
-define(SNAPSHOT_EXT, ".snap").
-define(JOURNAL_FILE, "event_log.dat").
-define(LEGACY_GLOBAL_INDEX_FILE, "global_index.dat").

-spec start() -> ok | {error, term()}.
start() ->
    global:trans(lock_id(), fun() ->
        maybe
            {ok, _, _, _} ?= read_committed_entries(),
            ensure_dir(snapshots_dir())
        end
    end).

-spec stop() -> ok.
stop() ->
    ok.

-spec append(StreamId, ExpectedSequence, Events) ->
    {ok, NewSequence} | {error, Reason}
when
    StreamId :: stream_id(),
    ExpectedSequence :: revision(),
    Events :: [event()],
    NewSequence :: revision(),
    Reason :: term().
append(StreamId, ExpectedSequence, Events) ->
    case es_contract_event_store:validate_append(StreamId, ExpectedSequence, Events) of
        ok ->
            global:trans(
                lock_id(),
                fun() -> append_locked(StreamId, ExpectedSequence, Events) end
            );
        {error, Reason} ->
            {error, Reason}
    end.

-spec append_locked(stream_id(), revision(), [event()]) ->
    {ok, revision()} | {error, term()}.
append_locked(StreamId, ExpectedSequence, Events) ->
    maybe
        {ok, Entries, Revisions, NextPosition} ?= read_committed_entries(),
        case maps:get(StreamId, Revisions, 0) of
            ExpectedSequence when Events =:= [] ->
                {ok, ExpectedSequence};
            ExpectedSequence ->
                NewEntries = lists:enumerate(NextPosition, Events),
                maybe
                    ok ?= replace_journal(Entries ++ NewEntries),
                    {ok, ExpectedSequence + length(Events)}
                end;
            ActualSequence ->
                {error, {wrong_expected_sequence, ExpectedSequence, ActualSequence}}
        end
    end.

-spec fold(StreamId, Fun, Acc0, Range) -> {ok, Acc1} | {error, Reason} when
    StreamId :: stream_id(),
    Fun :: fun(
        (
            Event :: event(),
            Sequence :: sequence(),
            AccIn
        ) -> AccOut
    ),
    Acc0 :: term(),
    Range :: es_contract_range:range(),
    Acc1 :: term(),
    AccIn :: term(),
    AccOut :: term(),
    Reason :: term().
fold(StreamId, FoldFun, InitialAcc, Range) when is_function(FoldFun, 3) ->
    From = es_contract_range:lower_bound(Range),
    To = es_contract_range:upper_bound(Range),
    maybe
        {ok, Entries, _, _} ?= read_committed_entries(),
        Fold = fun
            ({_, #{headers := #{stream_id := Id, sequence := Seq}} = Event}, Acc) when
                Id =:= StreamId, Seq >= From, Seq < To
            ->
                FoldFun(Event, Seq, Acc);
            (_, Acc) ->
                Acc
        end,
        {ok, lists:foldl(Fold, InitialAcc, Entries)}
    end.

-spec serialize_to_line(journal_entry() | snapshot()) -> binary().
serialize_to_line(Term) ->
    unicode:characters_to_binary(io_lib:format("~0p.~n", [Term])).

-spec store(snapshot()) -> ok | {error, es_contract_snapshot_store:store_error()}.
store(Snapshot) ->
    case es_contract_snapshot:validate(Snapshot) of
        ok ->
            global:trans(snapshot_lock_id(), fun() -> replace_snapshot(Snapshot) end);
        {error, Reason} ->
            {error, {invalid_snapshot, Reason}}
    end.

-spec replace_snapshot(snapshot()) -> ok | {error, {storage_failure, term()}}.
replace_snapshot(#{headers := #{stream_id := StreamId, revision := Revision}} = Snapshot) ->
    Path = snapshot_path(StreamId),
    case read_snapshot(Path) of
        {ok, #{headers := #{revision := Latest}}} when is_integer(Latest), Latest > Revision ->
            ok;
        {error, {storage_failure, _}} = Error ->
            Error;
        _ ->
            %% Absent, older, or unreadable and therefore repaired.
            write_snapshot(Path, Snapshot)
    end.

-spec write_snapshot(file:filename(), snapshot()) -> ok | {error, {storage_failure, term()}}.
write_snapshot(Path, Snapshot) ->
    TemporaryPath = temporary_path(Path),
    Result =
        maybe
            ok ?= ensure_dir(snapshots_dir()),
            ok ?= file:write_file(TemporaryPath, serialize_to_line(Snapshot), [exclusive]),
            ok ?= verify_terms(TemporaryPath, [Snapshot]),
            file:rename(TemporaryPath, Path)
        end,
    case Result of
        ok ->
            ok;
        {error, Reason} ->
            _ = file:delete(TemporaryPath),
            case Reason of
                {storage_failure, _} -> Result;
                _ -> {error, {storage_failure, Reason}}
            end
    end.

-spec load_latest(stream_id(), revision()) ->
    {ok, snapshot()} | not_found | {error, es_contract_snapshot_store:read_error()}.
load_latest(StreamId, MaxRevision) when is_integer(MaxRevision), MaxRevision >= 0 ->
    case read_snapshot(snapshot_path(StreamId)) of
        {ok, Snapshot} ->
            es_contract_snapshot_store:select(StreamId, MaxRevision, Snapshot);
        Other ->
            Other
    end.

-spec read_snapshot(file:filename()) ->
    {ok, term()} | not_found | {error, es_contract_snapshot_store:read_error()}.
read_snapshot(Path) ->
    case file:consult(Path) of
        {ok, [Snapshot]} ->
            {ok, Snapshot};
        {ok, _} ->
            {error, {corrupted_snapshot, invalid_file}};
        {error, enoent} ->
            not_found;
        {error, {_, _, _} = Reason} ->
            {error, {corrupted_snapshot, Reason}};
        {error, Reason} ->
            {error, {storage_failure, Reason}}
    end.

-spec events_dir() -> file:filename().
events_dir() ->
    filename:join(root_dir(), ?EVENTS_SUBDIR).

-spec snapshots_dir() -> file:filename().
snapshots_dir() ->
    filename:join(root_dir(), ?SNAPSHOTS_SUBDIR).

-spec snapshot_path(stream_id()) -> file:filename().
snapshot_path(StreamId) ->
    Digest = crypto:hash(sha256, term_to_binary(StreamId, [deterministic])),
    Name = binary_to_list(binary:encode_hex(Digest)) ++ ?SNAPSHOT_EXT,
    filename:join(snapshots_dir(), Name).

-spec root_dir() -> file:filename().
root_dir() ->
    to_string(application:get_env(es_store_file, root_dir, ?DEFAULT_ROOT_DIR)).

-spec ensure_dir(string()) -> ok | {error, atom()}.
ensure_dir(Dir) ->
    filelib:ensure_dir(filename:join(Dir, ".keep")).

-spec to_string(list() | binary() | atom()) -> string().
to_string(Value) when is_list(Value) ->
    Value;
to_string(Value) when is_binary(Value) ->
    binary_to_list(Value);
to_string(Value) when is_atom(Value) ->
    atom_to_list(Value).

%% Canonical event log

-spec fold_all(Fun, Acc0, Range) -> {ok, Acc1} | {error, Reason} when
    Fun :: fun((Event :: event(), Position :: es_contract_event_store:position(), AccIn) -> AccOut),
    Acc0 :: term(),
    Range :: es_contract_range:range(),
    Acc1 :: term(),
    AccIn :: term(),
    AccOut :: term(),
    Reason :: term().
fold_all(FoldFun, InitialAcc, Range) when is_function(FoldFun, 3) ->
    From = es_contract_range:lower_bound(Range),
    To = es_contract_range:upper_bound(Range),
    maybe
        {ok, Entries, _, _} ?= read_committed_entries(),
        Fold = fun
            ({Position, Event}, Acc) when Position >= From, Position < To ->
                FoldFun(Event, Position, Acc);
            (_, Acc) ->
                Acc
        end,
        {ok, lists:foldl(Fold, InitialAcc, Entries)}
    end.

%% Check the whole log before any consumer can see a prefix or an append
%% can replace it. A split history is incompatible even beside a canonical file.
-spec read_committed_entries() ->
    {ok, [journal_entry()], revisions(), position()} | {error, journal_error()}.
read_committed_entries() ->
    maybe
        ok ?= reject_split_journal(),
        {ok, Entries} ?= read_journal_entries(),
        {ok, Revisions, NextPosition} ?= validate_journal_entries(Entries, #{}, 0),
        {ok, Entries, Revisions, NextPosition}
    end.

-spec read_journal_entries() ->
    {ok, [term()]} | {error, atom() | {corrupted_event, invalid_journal}}.
read_journal_entries() ->
    Path = journal_path(),
    case file:read_link_info(Path) of
        {error, enoent} ->
            {ok, []};
        {ok, _} ->
            case file:consult(Path) of
                {error, {_, _, _}} -> {error, {corrupted_event, invalid_journal}};
                Result -> Result
            end;
        {error, _} = Error ->
            Error
    end.

-spec validate_journal_entries([term()], revisions(), position()) ->
    {ok, revisions(), position()} | {error, {corrupted_event, atom()}}.
validate_journal_entries([], Revisions, NextPosition) ->
    {ok, Revisions, NextPosition};
validate_journal_entries([{Position, Event} | Rest], Revisions, NextPosition) when
    is_integer(Position), Position >= NextPosition
->
    case es_contract_event_envelope:validate(Event) of
        ok ->
            {StreamId, Sequence} = es_contract_event_envelope:key(Event),
            case maps:get(StreamId, Revisions, 0) + 1 of
                Sequence ->
                    validate_journal_entries(Rest, Revisions#{StreamId => Sequence}, Position + 1);
                _ ->
                    {error, {corrupted_event, invalid_sequence}}
            end;
        {error, _} ->
            {error, {corrupted_event, invalid_event_envelope}}
    end;
validate_journal_entries(_, _, _) ->
    {error, {corrupted_event, invalid_journal}}.

-type split_error() :: atom() | {corrupted_event, legacy_split_journal}.

-spec reject_split_journal() -> ok | {error, split_error()}.
reject_split_journal() ->
    case file:read_link_info(legacy_global_index_path()) of
        {ok, _} ->
            {error, {corrupted_event, legacy_split_journal}};
        {error, enoent} ->
            reject_split_event_files();
        {error, _} = Error ->
            Error
    end.

-spec reject_split_event_files() -> ok | {error, split_error()}.
reject_split_event_files() ->
    case file:list_dir_all(events_dir()) of
        {ok, Names} ->
            case lists:any(fun is_legacy_event_file/1, Names) of
                true -> {error, {corrupted_event, legacy_split_journal}};
                false -> ok
            end;
        {error, enoent} ->
            ok;
        {error, _} = Error ->
            Error
    end.

-spec is_legacy_event_file(file:filename_all()) -> boolean().
is_legacy_event_file(Name) when is_binary(Name) ->
    filename:extension(Name) =:= list_to_binary(?EVENT_EXT);
is_legacy_event_file(Name) ->
    filename:extension(Name) =:= ?EVENT_EXT.

-spec replace_journal([journal_entry()]) -> ok | {error, term()}.
replace_journal(Entries) ->
    Path = journal_path(),
    TemporaryPath = temporary_path(Path),
    maybe
        ok ?= ensure_dir(root_dir()),
        {ok, Device} ?= file:open(TemporaryPath, [write, raw, binary, exclusive]),
        maybe
            ok ?= write_journal(Device, Entries),
            ok ?= verify_terms(TemporaryPath, Entries),
            ok ?= file:rename(TemporaryPath, Path)
        else
            {error, _} = Error ->
                _ = file:delete(TemporaryPath),
                Error
        end
    end.

%% Pretty-printing can succeed for values that cannot be read back, e.g. references.
-spec verify_terms(file:filename(), [journal_entry() | snapshot()]) ->
    ok | {error, atom() | {storage_failure, {encoding_failed, non_roundtrippable_term}}}.
verify_terms(Path, Terms) ->
    case file:consult(Path) of
        {ok, Terms} -> ok;
        {error, Reason} when is_atom(Reason) -> {error, Reason};
        _ -> {error, {storage_failure, {encoding_failed, non_roundtrippable_term}}}
    end.

%% ponytail: full-log replacement is O(n); use a transactional store when log size matters.
-spec write_journal(file:io_device(), [journal_entry()]) -> ok | {error, atom()}.
write_journal(Device, Entries) ->
    Result =
        maybe
            ok ?= file:write(Device, [serialize_to_line(Entry) || Entry <- Entries]),
            file:sync(Device)
        end,
    CloseResult = file:close(Device),
    case Result of
        ok -> CloseResult;
        {error, _} = Error -> Error
    end.

-spec lock_id() -> {{?MODULE, binary() | string()}, pid()}.
%% ponytail: one shared-root append lock; use PostgreSQL/Mnesia for independent VMs.
lock_id() ->
    {{?MODULE, filename:absname(root_dir())}, self()}.

%% Snapshot replacement never holds the journal lock.
snapshot_lock_id() ->
    {{?MODULE, {snapshots, filename:absname(root_dir())}}, self()}.

-spec journal_path() -> file:filename().
journal_path() ->
    filename:join(root_dir(), ?JOURNAL_FILE).

-spec temporary_path(file:filename()) -> file:filename().
temporary_path(Path) ->
    Path ++ ".tmp." ++ integer_to_list(erlang:unique_integer([positive, monotonic])).

-spec legacy_global_index_path() -> file:filename().
legacy_global_index_path() ->
    filename:join(root_dir(), ?LEGACY_GLOBAL_INDEX_FILE).
