-module(es_store_postgres).

-moduledoc """
PostgreSQL implementation of the event and snapshot store contracts.

Events and snapshots are stored as compressed Erlang external terms. Reads
require their atoms to be loaded on the node. Use stable data, not process
identities or executable terms. Event stream keys use deterministic encoding.
PostgreSQL owns the global position; positions, sequences and recording times
must fit a signed BIGINT. The indexed fields are projections of the original
envelope, never a source of defaults or schema upgrades.

Only the borrower can submit COMMIT, and only after taking the journal lock.
Publication is PostgreSQL's commit, not receipt of its reply. If the borrower
dies before submission the discarded session cannot commit. After submission
a successor's locked `head/1` waits for the transaction to resolve and takes
a fresh READ COMMITTED snapshot, including across connection manager restarts.
""".

-include_lib("epgsql/include/epgsql.hrl").

-behaviour(es_contract_event_store).
-behaviour(es_contract_snapshot_store).

-export([start/0, stop/0, start_link/0, append/3, fold/4, fold_all/3, store/1, load_latest/2]).
-export([head/1, global_head/0, command_committed/2, read_stream/3, read_all/2]).
-export_type([stream_id/0, sequence/0, revision/0, event/0, snapshot/0, position/0]).

-type stream_id() :: es_contract_stream:id().
-type sequence() :: es_contract_stream:sequence().
-type revision() :: es_contract_aggregate:revision().
-type event() :: es_contract_event_envelope:t().
-type snapshot() :: es_contract_snapshot:t().
-type position() :: es_contract_event_store:position().

-define(APP, es_store_postgres).
-define(MAX_BIGINT, 16#7FFFFFFFFFFFFFFF).
-define(INSERT_EVENT_SQL,
    "INSERT INTO es_events "
    "(aggregate_type, event_type, recorded_at, stream_id, sequence, command_id, event) "
    "VALUES ($1, $2, $3, $4, $5, $6, $7)"
).
-define(SELECT_EVENTS,
    "SELECT position, aggregate_type, event_type, recorded_at, "
    "stream_id, sequence, command_id, event FROM es_events "
).
%% ponytail: global append lock; partition only with a commit-ordered position allocator.
-define(EVENT_LOG_LOCK_SQL, "SELECT pg_advisory_xact_lock(1211474465, 1896208284)").
-define(UPSERT_SNAPSHOT_SQL,
    "INSERT INTO es_snapshots (stream_id, sequence, snapshot) VALUES ($1, $2, $3) "
    "ON CONFLICT (stream_id) DO UPDATE SET sequence = EXCLUDED.sequence, "
    "snapshot = EXCLUDED.snapshot WHERE es_snapshots.sequence <= EXCLUDED.sequence"
).

-spec start() -> ok | {error, {atom(), term()}}.
start() ->
    case application:ensure_all_started(?APP) of
        {ok, _Started} ->
            ok;
        {error, Reason} ->
            {error, Reason}
    end.

-spec stop() -> ok.
stop() ->
    case application:stop(?APP) of
        ok -> ok;
        {error, {not_started, ?APP}} -> ok
    end.

-spec start_link() -> gen_server:start_ret().
start_link() ->
    %% Load structural atoms before the first safe decode on a read-only node.
    {module, es_contract_event_envelope} = code:ensure_loaded(es_contract_event_envelope),
    {module, es_contract_message} = code:ensure_loaded(es_contract_message),
    {module, es_contract_snapshot} = code:ensure_loaded(es_contract_snapshot),
    es_store_postgres_pool:start_link(fun connect/1).

connect(Initialized) ->
    case epgsql:connect(connection_options()) of
        {ok, C} when not Initialized ->
            case
                epgsql:with_transaction(C, fun ensure_schema/1, #{
                    ensure_committed => true, reraise => false
                })
            of
                ok ->
                    {ok, C};
                {rollback, Reason} ->
                    ok = epgsql:close(C),
                    {error, Reason}
            end;
        Result ->
            Result
    end.

connection_options() ->
    [
        {host, config(host, "ES_POSTGRES_HOST", "127.0.0.1")},
        {port, config_port()},
        {database, config(database, "ES_POSTGRES_DATABASE", "es_xp")},
        {username, config(username, "ES_POSTGRES_USERNAME", "es_xp")},
        {password, config(password, "ES_POSTGRES_PASSWORD", "es_xp")}
    ].

config(Key, EnvironmentKey, Default) ->
    case application:get_env(?APP, Key) of
        {ok, Value} ->
            to_string(Value);
        undefined ->
            case os:getenv(EnvironmentKey) of
                false -> Default;
                Value -> Value
            end
    end.

-spec config_port() -> inet:port_number().
config_port() ->
    case application:get_env(?APP, port) of
        {ok, Value} when is_integer(Value), Value > 0, Value =< 65535 ->
            Value;
        {ok, Value} ->
            parse_port(to_string(Value));
        undefined ->
            parse_port(config(port, "ES_POSTGRES_PORT", "5432"))
    end.

-spec parse_port(string()) -> inet:port_number().
parse_port(Value) ->
    case string:to_integer(Value) of
        {Port, []} when Port > 0, Port =< 65535 ->
            Port;
        _ ->
            error({invalid_postgres_port, Value})
    end.

-spec to_string(string() | binary() | atom()) -> string().
to_string(Value) when is_list(Value) ->
    Value;
to_string(Value) when is_binary(Value) ->
    binary_to_list(Value);
to_string(Value) when is_atom(Value) ->
    atom_to_list(Value).

ensure_schema(Connection) ->
    %% Serialize concurrent first opens, including CREATE TABLE IF NOT EXISTS.
    lock(Connection),
    execute_statements(Connection, [
        "CREATE TABLE IF NOT EXISTS es_events ("
        "aggregate_type TEXT NOT NULL, "
        "event_type BYTEA NOT NULL, "
        "recorded_at BIGINT NOT NULL CHECK (recorded_at >= 0), "
        "stream_id BYTEA NOT NULL, "
        "sequence BIGINT NOT NULL CHECK (sequence > 0), "
        "position BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, "
        "command_id BYTEA NOT NULL CHECK (octet_length(command_id) = 16), "
        "event BYTEA NOT NULL, "
        "UNIQUE (stream_id, sequence))",
        %% Reject a pre-envelope table before creating any indexes or snapshot tables.
        ?SELECT_EVENTS "LIMIT 0",
        "CREATE INDEX IF NOT EXISTS es_events_by_command ON es_events (stream_id, command_id)",
        "CREATE INDEX IF NOT EXISTS es_events_type_position_idx "
        "ON es_events (aggregate_type, event_type, position)",
        "CREATE INDEX IF NOT EXISTS es_events_type_recorded_at_position_idx "
        "ON es_events (aggregate_type, recorded_at, position)",
        "CREATE TABLE IF NOT EXISTS es_snapshots ("
        "stream_id BYTEA PRIMARY KEY, "
        "sequence BIGINT NOT NULL CHECK (sequence >= 0), "
        "snapshot BYTEA NOT NULL)"
    ]).

execute_statements(_Connection, []) ->
    ok;
execute_statements(Connection, [Statement | Rest]) ->
    case epgsql:equery(Connection, Statement) of
        {ok, _Count} ->
            execute_statements(Connection, Rest);
        {ok, _Columns, []} ->
            execute_statements(Connection, Rest);
        {error, #error{codename = undefined_column} = Reason} ->
            error({incompatible_journal, Reason});
        {error, Reason} ->
            error(Reason)
    end.

-spec append(stream_id(), revision(), [event()]) -> {ok, revision()} | {error, term()}.
append(Stream, Expected, Events) ->
    maybe
        {ok, Id} ?= es_contract_event_store:validate_batch(Stream, Expected, Events),
        es_store_postgres_pool:run(fun(C) ->
            append_locked(C, stream_key(Stream), Id, Expected, Events)
        end)
    end.

append_locked(C, Key, Id, Expected, Events) ->
    begin_locked(C),
    case Id =/= undefined andalso committed(C, Key, Id) of
        true ->
            rollback(C, command_already_committed);
        false ->
            case revision(C, Key) of
                Expected ->
                    Count = insert_events(C, Events, Key),
                    commit(C, Count > 0),
                    {ok, Expected + Count};
                Actual ->
                    rollback(C, {wrong_expected_revision, Expected, Actual})
            end
    end.

-spec head(stream_id()) -> {ok, revision()} | {error, term()}.
head(Stream) ->
    es_store_postgres_pool:run(fun(C) ->
        Key = stream_key(Stream),
        begin_locked(C),
        Head = revision(C, Key),
        commit(C, false),
        {ok, Head}
    end).

-spec global_head() -> {ok, position() | empty} | {error, term()}.
global_head() ->
    es_store_postgres_pool:run(fun(C) ->
        case query(C, "SELECT MAX(position) FROM es_events", []) of
            [{null}] -> {ok, empty};
            [{Position}] -> {ok, Position}
        end
    end).

-spec command_committed(stream_id(), es_contract_command_envelope:id()) ->
    {ok, boolean()} | {error, term()}.
command_committed(Stream, Id) ->
    es_store_postgres_pool:run(fun(C) -> {ok, committed(C, stream_key(Stream), Id)} end).

committed(C, Key, Id) ->
    [{Exists}] = query(
        C,
        "SELECT EXISTS (SELECT 1 FROM es_events WHERE stream_id = $1 AND command_id = $2)",
        [Key, Id]
    ),
    Exists.

revision(C, Key) ->
    [{Actual}] = query(
        C, "SELECT COALESCE(MAX(sequence), 0) FROM es_events WHERE stream_id = $1", [Key]
    ),
    Actual.

begin_locked(C) ->
    command(C, "BEGIN ISOLATION LEVEL READ COMMITTED"),
    lock(C).

%% Never combine this statement with a membership or revision read: its
%% snapshot may predate the release of the lock by the previous publisher.
lock(C) ->
    [_] = query(C, ?EVENT_LOG_LOCK_SQL, []),
    ok.

query(C, Sql, Params) ->
    case epgsql:equery(C, Sql, Params) of
        {ok, _, Rows} -> Rows;
        {error, Reason} -> throw({storage_failure, Reason})
    end.

command(C, Sql) ->
    case epgsql:squery(C, Sql) of
        {ok, [], []} -> ok;
        {error, Reason} -> throw({storage_failure, Reason})
    end.

rollback(C, Reason) ->
    command(C, "ROLLBACK"),
    {error, Reason}.

%% A successful simple-query response can also mean ROLLBACK. The command
%% tag must be read before the connection can be returned to another caller.
commit(C, Publishing) ->
    Failure =
        case Publishing of
            true -> outcome_unknown;
            false -> storage_failure
        end,
    try
        case epgsql:squery(C, "COMMIT") of
            {ok, [], []} ->
                case epgsql:get_cmd_status(C) of
                    {ok, commit} -> ok;
                    {ok, rollback} -> throw({storage_failure, rollback});
                    {ok, Tag} -> throw({Failure, {unexpected_commit_status, Tag}})
                end;
            {error, #error{severity = error} = Rejection} ->
                throw({storage_failure, Rejection});
            {error, Reason} ->
                throw({Failure, Reason})
        end
    catch
        exit:Why -> throw({Failure, Why})
    end.

insert_events(_, [], _) ->
    0;
insert_events(C, Events, Key) ->
    Params = [parameters(Event, Key) || Event <- Events],
    case epgsql:parse(C, ?INSERT_EVENT_SQL) of
        {ok, Statement} ->
            {[], Results} = epgsql:execute_batch(C, Statement, Params),
            check_inserts(Results, Params, 0);
        {error, Reason} ->
            throw({storage_failure, Reason})
    end.

check_inserts([], [], N) -> N;
check_inserts([{ok, 1} | Rest], [_ | Params], N) -> check_inserts(Rest, Params, N + 1);
check_inserts([{error, Reason} | _], _, _) -> throw({storage_failure, Reason});
check_inserts(_, _, _) -> throw({storage_failure, incomplete_insert}).

parameters(#{metadata := Metadata, data := Data} = Event, Key) ->
    {Aggregate, Type, RecordedAt, Sequence, CommandId} = event_columns(Event),
    case Sequence =< ?MAX_BIGINT andalso RecordedAt =< ?MAX_BIGINT of
        true ->
            stable(Metadata),
            stable(Data),
            [Aggregate, Type, RecordedAt, Key, Sequence, CommandId, encode(Event)];
        false ->
            throw({storage_failure, {encoding_failed, bigint_out_of_range}})
    end.

event_columns(#{
    headers := #{
        stream_id := {Aggregate, _},
        sequence := Sequence,
        command_id := CommandId,
        recorded_at := RecordedAt
    },
    data := #{type := Type}
}) ->
    {atom_to_binary(Aggregate, utf8), type_to_binary(Type), RecordedAt, Sequence, CommandId}.

stream_key(StreamId) ->
    stable(StreamId),
    term_to_binary(StreamId, [compressed, deterministic]).

%% Process-local terms have an external encoding, but no persistent identity.
stable(Value) when is_pid(Value); is_port(Value); is_reference(Value); is_function(Value) ->
    throw({storage_failure, {encoding_failed, unstable_term}});
stable([H | T]) ->
    stable(H),
    stable(T);
stable(Tuple) when is_tuple(Tuple) ->
    stable_tuple(Tuple, tuple_size(Tuple));
stable(Map) when is_map(Map) ->
    maps:foreach(
        fun(K, V) ->
            stable(K),
            stable(V)
        end,
        Map
    );
stable(_) ->
    ok.

stable_tuple(_, 0) ->
    ok;
stable_tuple(T, I) ->
    stable(element(I, T)),
    stable_tuple(T, I - 1).

-spec type_to_binary(es_contract_message:type()) -> binary().
type_to_binary(Type) when is_atom(Type) -> atom_to_binary(Type, utf8);
type_to_binary(Type) when is_binary(Type) -> Type.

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
page(View, {From, To}, Limit) when
    is_integer(From) andalso From >= 0 andalso
        (To =:= infinity orelse (is_integer(To) andalso To >= From))
->
    es_store_postgres_pool:run(fun(C) ->
        Rows = select_rows(C, View, From, To, min(Limit, ?MAX_BIGINT)),
        decode_rows(Rows, View, [])
    end);
page(_, Range, _) ->
    {error, {invalid_range, Range}}.

select_rows(C, View, From, To, Limit) ->
    {Sql, Params} =
        case View of
            {stream, Stream} ->
                {
                    ?SELECT_EVENTS
                    "WHERE sequence BETWEEN $1 AND $2 AND stream_id = $4 "
                    "ORDER BY sequence LIMIT $3",
                    [stream_key(Stream)]
                };
            global ->
                {?SELECT_EVENTS "WHERE position BETWEEN $1 AND $2 ORDER BY position LIMIT $3", []}
        end,
    case From > ?MAX_BIGINT orelse From =:= To of
        true ->
            [];
        false ->
            Last = min(To, ?MAX_BIGINT + 1) - 1,
            query(C, Sql, [From, Last, Limit | Params])
    end.

decode_rows([], _, Acc) ->
    {ok, lists:reverse(Acc)};
decode_rows([{Pos, Aggregate, Type, At, Key, Seq, Id, Bytes} | Rest], View, Acc) ->
    case decode_event(Bytes, Key, {Aggregate, Type, At, Seq, Id}) of
        {ok, Event} ->
            Item =
                case View of
                    global -> {Pos, Event};
                    {stream, _} -> Event
                end,
            decode_rows(Rest, View, [Item | Acc]);
        {error, Reason} ->
            {error, {corrupted_event, Reason}}
    end.

decode_event(Encoded, Key, Columns) ->
    try
        case binary_to_term(Encoded, [safe, used]) of
            {Event, Used} when Used =:= byte_size(Encoded) ->
                validate_event(Event, Key, Columns);
            _ ->
                {error, invalid_encoding}
        end
    catch
        error:badarg -> {error, invalid_encoding};
        throw:{storage_failure, {encoding_failed, Reason}} -> {error, Reason}
    end.

validate_event(Event, Key, Columns) ->
    maybe
        ok ?= es_contract_event_envelope:validate(Event),
        #{headers := #{stream_id := Stream}, metadata := Metadata, data := Data} = Event,
        stable(Metadata),
        stable(Data),
        case event_columns(Event) =:= Columns andalso stream_key(Stream) =:= Key of
            true -> {ok, Event};
            false -> {error, inconsistent_event_columns}
        end
    end.

-spec fold(
    stream_id(), fun((event(), sequence(), term()) -> term()), term(), es_contract_range:range()
) ->
    {ok, term()} | {error, term()}.
fold(Stream, Fun, Acc, Range) ->
    reduce(read_stream(Stream, Range, ?MAX_BIGINT), Fun, Acc).

-spec fold_all(fun((event(), position(), term()) -> term()), term(), es_contract_range:range()) ->
    {ok, term()} | {error, term()}.
fold_all(Fun, Acc, Range) ->
    reduce(read_all(Range, ?MAX_BIGINT), Fun, Acc).

%% Do not hold the loan across arbitrary consumer code.
reduce({ok, Items}, Fun, Initial) ->
    Step = fun
        ({Position, Event}, Acc) -> Fun(Event, Position, Acc);
        (#{headers := #{sequence := Seq}} = Event, Acc) -> Fun(Event, Seq, Acc)
    end,
    try
        {ok, lists:foldl(Step, Initial, Items)}
    catch
        Class:Reason -> {error, {Class, Reason}}
    end;
reduce({error, _} = Error, _, _) ->
    Error.

-spec store(snapshot()) -> ok | {error, es_contract_snapshot_store:store_error()}.
store(Snapshot) ->
    case es_contract_snapshot:validate(Snapshot) of
        ok ->
            case Snapshot of
                #{headers := #{revision := Revision}} when Revision > ?MAX_BIGINT ->
                    {error, {invalid_snapshot, revision_out_of_range}};
                _ ->
                    es_store_postgres_pool:run(fun(C) ->
                        stable(Snapshot),
                        store_snapshot(C, Snapshot)
                    end)
            end;
        {error, Reason} ->
            {error, {invalid_snapshot, Reason}}
    end.

-spec load_latest(stream_id(), revision()) ->
    {ok, snapshot()} | not_found | {error, es_contract_snapshot_store:read_error()}.
load_latest(StreamId, MaxRevision) when is_integer(MaxRevision), MaxRevision >= 0 ->
    es_store_postgres_pool:run(fun(C) -> load_snapshot(C, StreamId, MaxRevision) end).

-spec store_snapshot(pid(), snapshot()) -> ok.
store_snapshot(
    Connection, #{headers := #{stream_id := StreamId, revision := Revision}} = Snapshot
) ->
    case
        epgsql:equery(Connection, ?UPSERT_SNAPSHOT_SQL, [
            stream_key(StreamId), Revision, encode(Snapshot)
        ])
    of
        {ok, _Count} ->
            ok;
        {error, Reason} ->
            throw({storage_failure, Reason})
    end.

%% The `sequence` column holds the snapshot revision.
-spec load_snapshot(pid(), stream_id(), revision()) ->
    {ok, snapshot()} | not_found | {error, es_contract_snapshot_store:read_error()}.
load_snapshot(Connection, StreamId, MaxRevision) ->
    case
        epgsql:equery(
            Connection,
            "SELECT snapshot FROM es_snapshots WHERE stream_id = $1 AND sequence <= $2",
            [stream_key(StreamId), min(MaxRevision, ?MAX_BIGINT)]
        )
    of
        {ok, _Columns, [{Encoded}]} ->
            decode_snapshot(StreamId, MaxRevision, Encoded);
        {ok, _Columns, []} ->
            not_found;
        {error, Reason} ->
            throw({storage_failure, Reason})
    end.

decode_snapshot(StreamId, MaxRevision, Encoded) ->
    try binary_to_term(Encoded, [safe, used]) of
        {Snapshot, Used} when Used =:= byte_size(Encoded) ->
            es_contract_snapshot_store:select(StreamId, MaxRevision, Snapshot);
        _ ->
            {error, {corrupted_snapshot, invalid_encoding}}
    catch
        error:badarg -> {error, {corrupted_snapshot, invalid_encoding}}
    end.

-spec encode(event() | snapshot()) -> binary().
encode(Term) ->
    term_to_binary(Term, [compressed]).
