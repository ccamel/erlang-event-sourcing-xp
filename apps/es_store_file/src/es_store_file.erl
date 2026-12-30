-module(es_store_file).
-moduledoc """
Pedagogical file-based implementation of the event and snapshot store.

The canonical `event_log.dat` holds one `{Position, Envelope}` Erlang term
per line. Use stable values that round-trip through UTF-8 term text, not
process-local identifiers or executable state. Appends verify the replacement
before publishing it. Both folds return the original versioned envelopes.
A legacy split log or an incompatible record blocks opening, reading and
appending; conversion, if needed, is an offline operation.

Use one VM with exclusive access to the directory on a local filesystem
supporting atomic same-directory replacement. A single owner grants the
caller a monitored slot. Only its submission can start publication. After
acceptance, the owner finishes the rename before granting another slot or
answering reads, regardless of caller lifetime. This covers process failure,
not power loss or directory durability.

Snapshots live separately under `snapshots/`, one file per stream named by a
digest of the exact stream ID, replaced atomically and verified like the log.
""".

-behaviour(es_contract_event_store).
-behaviour(es_contract_snapshot_store).
-behaviour(gen_statem).

-export([child_spec/0, start_link/1, init/1, callback_mode/0, handle_event/4]).

-export([
    start/0,
    stop/0,
    fold/4,
    fold_all/3,
    append/3,
    command_committed/2,
    head/1,
    global_head/0,
    read_stream/3,
    read_all/2,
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

-define(DEFAULT_ROOT_DIR, "./data/store").
-define(SNAPSHOTS_SUBDIR, "snapshots").
-define(SNAPSHOT_EXT, ".snap").

-spec start() -> ok | {error, term()}.
start() ->
    case application:ensure_all_started(?MODULE) of
        {ok, _} ->
            read(validate);
        {error, {?MODULE, {{shutdown, {failed_to_start_child, ?MODULE, Reason}}, _}}} ->
            {error, Reason};
        {error, Reason} ->
            {error, Reason}
    end.

-spec stop() -> ok.
stop() ->
    case application:stop(?MODULE) of
        ok -> ok;
        {error, {not_started, ?MODULE}} -> ok
    end.

-doc false.
-spec child_spec() -> supervisor:child_spec().
child_spec() ->
    Root = filename:absname(root_dir()),
    #{id => ?MODULE, start => {?MODULE, start_link, [Root]}, shutdown => infinity}.

-doc false.
-spec start_link(string()) -> gen_statem:start_ret().
start_link(Root) ->
    gen_statem:start_link({local, ?MODULE}, ?MODULE, Root, []).

-doc false.
-spec init(string()) -> {ok, ready, es_store_file_journal:journal()} | {stop, term()}.
init(Root) ->
    maybe
        {ok, Log} ?= es_store_file_journal:open(Root),
        ok ?= ensure_dir(filename:join(Root, ?SNAPSHOTS_SUBDIR)),
        {ok, ready, Log}
    else
        {error, Reason} -> {stop, Reason}
    end.

-doc false.
-spec callback_mode() -> handle_event_function.
callback_mode() -> handle_event_function.

-doc false.
-spec handle_event(gen_statem:event_type(), term(), term(), es_store_file_journal:journal()) ->
    gen_statem:handle_event_result().
handle_event({call, {Pid, _} = From}, acquire, ready, Log) ->
    Grant = monitor(process, Pid),
    {next_state, {granted, Pid, Grant}, Log, [{reply, From, {ok, self(), Grant}}]};
handle_event({call, From}, {read, Query}, ready, Log) ->
    {keep_state_and_data, [{reply, From, es_store_file_journal:read(Log, Query)}]};
handle_event({call, {Pid, _} = From}, {submit, Grant, S, Rev, Batch}, {granted, Pid, Grant}, Log) ->
    _ = demonitor(Grant, [flush]),
    Result =
        maybe
            {ok, Id} ?= es_contract_event_store:validate_batch(S, Rev, Batch),
            ok ?= check_key(S),
            es_store_file_journal:append(Log, S, Rev, Id, Batch)
        end,
    case Result of
        {ok, Updated} ->
            {next_state, ready, Updated, [{reply, From, {ok, Rev + length(Batch)}}]};
        {error, _} = Error ->
            {next_state, ready, Log, [{reply, From, Error}]}
    end;
handle_event({call, From}, {submit, _, _, _, _}, _, _) ->
    {keep_state_and_data, [{reply, From, {error, {storage_failure, invalid_grant}}}]};
handle_event({call, _}, _, {granted, _, _}, _) ->
    {keep_state_and_data, [postpone]};
handle_event(info, {'DOWN', Grant, process, Pid, _}, {granted, Pid, Grant}, Log) ->
    {next_state, ready, Log};
handle_event(info, _, _, _) ->
    keep_state_and_data.

-spec append(stream_id(), revision(), [event()]) -> {ok, revision()} | {error, term()}.
append(Stream, Revision, Batch) ->
    maybe
        {ok, Owner, Grant} ?= call(?MODULE, acquire, storage_failure),
        call(Owner, {submit, Grant, Stream, Revision, Batch}, outcome_unknown)
    end.

%% Address submission to the granting PID, never a replacement by name.
call(Owner, Request, Failure) ->
    try gen_statem:call(Owner, Request, infinity) of
        Reply -> Reply
    catch
        exit:Reason -> {error, {Failure, Reason}}
    end.

read(Query) ->
    call(?MODULE, {read, Query}, storage_failure).

%% A process-local identity cannot be looked up in the UTF-8 term log.
check_key(Stream) ->
    maybe
        {ok, Tokens, _} ?=
            erl_scan:string(unicode:characters_to_list(es_store_file_journal:encode(Stream))),
        {ok, Stream} ?= erl_parse:parse_term(Tokens),
        ok
    else
        _ -> {error, {storage_failure, {encoding_failed, non_roundtrippable_term}}}
    end.

-spec command_committed(stream_id(), es_contract_command_envelope:id()) ->
    {ok, boolean()} | {error, term()}.
command_committed(Stream, Id) ->
    maybe
        ok ?= check_key(Stream),
        read({committed, Stream, Id})
    end.

-spec head(stream_id()) -> {ok, revision()} | {error, term()}.
head(Stream) ->
    maybe
        ok ?= check_key(Stream),
        read({head, Stream})
    end.

-spec global_head() -> {ok, position() | empty} | {error, term()}.
global_head() ->
    read(global_head).

-spec read_stream(stream_id(), es_contract_range:range(), pos_integer()) ->
    {ok, [event()]} | {error, term()}.
read_stream(Stream, Range, Limit) ->
    page({stream, Stream}, Range, Limit).

-spec read_all(es_contract_range:range(), pos_integer()) ->
    {ok, [{position(), event()}]} | {error, term()}.
read_all(Range, Limit) ->
    page(global, Range, Limit).

page(_, _, Limit) when not is_integer(Limit) orelse Limit =< 0 ->
    {error, {invalid_limit, Limit}};
page(Scope, {From, To} = Range, Limit) when
    is_integer(From) andalso From >= 0 andalso
        (To =:= infinity orelse (is_integer(To) andalso To >= From))
->
    scan(Scope, Range, Limit);
page(_, Range, _) ->
    {error, {invalid_range, Range}}.

scan(global, Range, Limit) ->
    read({page, global, Range, Limit});
scan({stream, Stream} = Scope, Range, Limit) ->
    maybe
        ok ?= check_key(Stream),
        read({page, Scope, Range, Limit})
    end.

-spec fold(
    stream_id(), fun((event(), sequence(), term()) -> term()), term(), es_contract_range:range()
) ->
    {ok, term()} | {error, term()}.
fold(Stream, Fun, Acc, Range) ->
    reduce(scan({stream, Stream}, Range, infinity), Fun, Acc).

-spec fold_all(fun((event(), position(), term()) -> term()), term(), es_contract_range:range()) ->
    {ok, term()} | {error, term()}.
fold_all(Fun, Acc, Range) ->
    reduce(scan(global, Range, infinity), Fun, Acc).

%% Run consumer code in the caller, outside the exclusive slot.
reduce({ok, Rows}, Fun, Acc) ->
    Step = fun
        ({Position, Event}, A) -> Fun(Event, Position, A);
        (#{headers := #{sequence := Seq}} = Event, A) -> Fun(Event, Seq, A)
    end,
    {ok, lists:foldl(Step, Acc, Rows)};
reduce({error, _} = Error, _, _) ->
    Error.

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
    TemporaryPath = es_store_file_journal:temporary_path(Path),
    Result =
        maybe
            ok ?= ensure_dir(snapshots_dir()),
            ok ?=
                file:write_file(TemporaryPath, es_store_file_journal:encode(Snapshot), [exclusive]),
            ok ?= es_store_file_journal:verify(TemporaryPath, [Snapshot]),
            file:rename(TemporaryPath, Path)
        end,
    case Result of
        ok ->
            ok;
        {error, Reason} ->
            _ = file:delete(TemporaryPath),
            {error, {storage_failure, Reason}}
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

%% Snapshot replacement never holds the journal lock.
snapshot_lock_id() ->
    {{?MODULE, {snapshots, filename:absname(root_dir())}}, self()}.
