-module(es_store_postgres).

-moduledoc """
PostgreSQL implementation of the event and snapshot store contracts.

Events and snapshots are stored as compressed Erlang external terms. Reads
require their atoms to be loaded on the node. Use stable data, not process
identities or executable terms. Event stream keys use deterministic encoding.
PostgreSQL owns the global position; positions, sequences and recording times
must fit a signed BIGINT. The indexed fields are projections of the original
envelope, never a source of defaults or schema upgrades.
""".

-include_lib("epgsql/include/epgsql.hrl").

-behaviour(es_contract_event_store).
-behaviour(es_contract_snapshot_store).
-behaviour(gen_server).

-export([start/0, stop/0, start_link/0, append/3, fold/4, fold_all/3, store/1, load_latest/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-type stream_id() :: es_contract_stream:id().
-type sequence() :: es_contract_stream:sequence().
-type revision() :: es_contract_aggregate:revision().
-type event() :: es_contract_event_envelope:t().
-type snapshot() :: es_contract_snapshot:t().
-type state() :: #{connection := pid() | undefined}.

-define(APP, es_store_postgres).
-define(MAX_BIGINT, 16#7FFFFFFFFFFFFFFF).
-define(SERVER, ?MODULE).
-define(INSERT_EVENT_SQL,
    "INSERT INTO es_events (aggregate_type, event_type, recorded_at, stream_id, sequence, event) "
    "VALUES ($1, $2, $3, $4, $5, $6)"
).
-define(SELECT_EVENTS,
    "SELECT position, aggregate_type, event_type, recorded_at, stream_id, sequence, event "
    "FROM es_events "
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
    case erlang:whereis(?SERVER) of
        undefined ->
            ok;
        Pid ->
            gen_server:stop(Pid)
    end.

-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

-spec append(stream_id(), revision(), [event()]) -> {ok, revision()} | {error, term()}.
append(StreamId, ExpectedSequence, Events) ->
    case es_contract_event_store:validate_append(StreamId, ExpectedSequence, Events) of
        ok ->
            gen_server:call(?SERVER, {append, StreamId, ExpectedSequence, Events}, infinity);
        {error, _} = Error ->
            Error
    end.

-spec fold(
    stream_id(), fun((event(), sequence(), AccIn) -> AccOut), Acc0, es_contract_range:range()
) ->
    {ok, AccOut} | {error, term()}
when
    AccIn :: term(),
    AccOut :: term(),
    Acc0 :: AccIn.
fold(StreamId, FoldFun, Acc0, Range) when is_function(FoldFun, 3) ->
    gen_server:call(?SERVER, {fold, StreamId, FoldFun, Acc0, Range}, infinity).

-spec fold_all(
    fun((event(), es_contract_event_store:position(), AccIn) -> AccOut),
    Acc0,
    es_contract_range:range()
) -> {ok, AccOut} | {error, term()} when
    AccIn :: term(),
    AccOut :: term(),
    Acc0 :: AccIn.
fold_all(FoldFun, Acc0, Range) when is_function(FoldFun, 3) ->
    gen_server:call(?SERVER, {fold_all, FoldFun, Acc0, Range}, infinity).

-spec store(snapshot()) -> ok | {error, es_contract_snapshot_store:store_error()}.
store(Snapshot) ->
    case es_contract_snapshot:validate(Snapshot) of
        ok ->
            case Snapshot of
                #{headers := #{revision := Revision}} when Revision > ?MAX_BIGINT ->
                    {error, {invalid_snapshot, revision_out_of_range}};
                _ ->
                    snapshot_call({store, Snapshot})
            end;
        {error, Reason} ->
            {error, {invalid_snapshot, Reason}}
    end.

-spec load_latest(stream_id(), revision()) ->
    {ok, snapshot()} | not_found | {error, es_contract_snapshot_store:read_error()}.
load_latest(StreamId, MaxRevision) when is_integer(MaxRevision), MaxRevision >= 0 ->
    snapshot_call({load_latest, StreamId, MaxRevision}).

%% An unavailable store is a reported failure: snapshots are optional.
snapshot_call(Request) ->
    try
        gen_server:call(?SERVER, Request, infinity)
    catch
        exit:Reason -> {error, {storage_failure, Reason}}
    end.

-spec init([]) -> {ok, #{connection := undefined}}.
init([]) ->
    %% Load the structural atoms before the first safe decode, even on a read-only node.
    {module, es_contract_event_envelope} = code:ensure_loaded(es_contract_event_envelope),
    {module, es_contract_message} = code:ensure_loaded(es_contract_message),
    {module, es_contract_snapshot} = code:ensure_loaded(es_contract_snapshot),
    {ok, #{connection => undefined}}.

-spec handle_call(term(), gen_server:from(), state()) -> {reply, term(), state()}.
handle_call(Request, _From, State0) ->
    case ensure_connection(State0) of
        {ok, Connection, State} ->
            {reply, execute_request(Request, Connection), State};
        {error, Reason, State} ->
            {reply, request_error(Request, Reason), State}
    end.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Request, State) ->
    {noreply, State}.

-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info(_Info, State) ->
    {noreply, State}.

-spec terminate(term(), state()) -> ok.
terminate(_Reason, #{connection := undefined}) ->
    ok;
terminate(_Reason, #{connection := Connection}) ->
    close_connection(Connection).

-spec code_change(term(), state(), term()) -> {ok, state()}.
code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

-spec ensure_connection(state()) -> {ok, pid(), state()} | {error, term(), state()}.
ensure_connection(#{connection := undefined} = State) ->
    case connect() of
        {ok, Connection} ->
            case ensure_schema(Connection) of
                ok ->
                    {ok, Connection, State#{connection := Connection}};
                {error, Reason} ->
                    close_connection(Connection),
                    {error, Reason, State}
            end;
        {error, Reason} ->
            {error, Reason, State}
    end;
ensure_connection(#{connection := Connection} = State) ->
    {ok, Connection, State}.

connect() ->
    epgsql:connect(connection_options()).

-spec close_connection(pid()) -> ok.
close_connection(Connection) ->
    try epgsql:close(Connection) of
        _ ->
            ok
    catch
        _:_ ->
            ok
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
    execute_statements(Connection, [
        "CREATE TABLE IF NOT EXISTS es_events ("
        "aggregate_type TEXT NOT NULL, "
        "event_type BYTEA NOT NULL, "
        "recorded_at BIGINT NOT NULL CHECK (recorded_at >= 0), "
        "stream_id BYTEA NOT NULL, "
        "sequence BIGINT NOT NULL CHECK (sequence > 0), "
        "position BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, "
        "event BYTEA NOT NULL, "
        "UNIQUE (stream_id, sequence))",
        %% Reject a pre-envelope table before creating any indexes or snapshot tables.
        ?SELECT_EVENTS "LIMIT 0",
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
            {error, {incompatible_journal, Reason}};
        {error, Reason} ->
            {error, Reason}
    end.

execute_request({append, StreamId, ExpectedSequence, Events}, Connection) ->
    append_events(Connection, StreamId, ExpectedSequence, Events);
execute_request({fold, StreamId, FoldFun, Acc0, Range}, Connection) ->
    fold_events(Connection, stream_query(StreamId, Range), sequence, FoldFun, Acc0);
execute_request({fold_all, FoldFun, Acc0, Range}, Connection) ->
    fold_events(Connection, global_query(Range), position, FoldFun, Acc0);
execute_request({store, Snapshot}, Connection) ->
    store_snapshot(Connection, Snapshot);
execute_request({load_latest, StreamId, MaxRevision}, Connection) ->
    load_snapshot(Connection, StreamId, MaxRevision).

request_error({store, _Snapshot}, Reason) ->
    {error, {storage_failure, Reason}};
request_error({load_latest, _StreamId, _MaxRevision}, Reason) ->
    {error, {storage_failure, Reason}};
request_error(_Request, Reason) ->
    {error, Reason}.

-spec append_events(pid(), stream_id(), revision(), [event()]) ->
    {ok, revision()} | {error, term()}.
append_events(Connection, StreamId, ExpectedSequence, Events) ->
    try
        epgsql:with_transaction(Connection, fun(TransactionConnection) ->
            ok = lock_event_log(TransactionConnection),
            ActualSequence = stream_sequence(TransactionConnection, StreamId),
            case ActualSequence of
                ExpectedSequence ->
                    ok = insert_events(TransactionConnection, Events),
                    {ok, ExpectedSequence + length(Events)};
                _ ->
                    {error, {wrong_expected_sequence, ExpectedSequence, ActualSequence}}
            end
        end)
    of
        {ok, _} = Result ->
            Result;
        {error, _} = Error ->
            Error;
        {rollback, Reason} ->
            {error, Reason}
    catch
        Class:Reason ->
            {error, {Class, Reason}}
    end.

-spec lock_event_log(pid()) -> ok.
lock_event_log(Connection) ->
    case epgsql:equery(Connection, ?EVENT_LOG_LOCK_SQL) of
        {ok, _Count} ->
            ok;
        {ok, _Columns, _Rows} ->
            ok;
        {error, Reason} ->
            error({event_log_lock_failed, Reason})
    end.

-spec stream_sequence(pid(), stream_id()) -> revision().
stream_sequence(Connection, StreamId) ->
    case
        epgsql:equery(
            Connection,
            "SELECT COALESCE(MAX(sequence), 0) FROM es_events WHERE stream_id = $1",
            [stream_key(StreamId)]
        )
    of
        {ok, _Columns, [{ActualSequence}]} ->
            ActualSequence;
        {error, Reason} ->
            error({stream_sequence_failed, Reason})
    end.

-spec insert_events(pid(), [event()]) -> ok.
insert_events(_Connection, []) ->
    ok;
insert_events(Connection, [Event | Rest]) ->
    {Aggregate, Type, RecordedAt, StreamKey, Sequence} = event_columns(Event),
    case
        epgsql:equery(Connection, ?INSERT_EVENT_SQL, [
            Aggregate, Type, RecordedAt, StreamKey, Sequence, encode(Event)
        ])
    of
        {ok, 1} ->
            insert_events(Connection, Rest);
        {error, Reason} ->
            error({insert_failed, Reason})
    end.

event_columns(#{
    headers := #{
        stream_id := {Aggregate, _} = StreamId,
        sequence := Sequence,
        recorded_at := RecordedAt
    },
    data := #{type := Type}
}) ->
    {
        atom_to_binary(Aggregate, utf8),
        type_to_binary(Type),
        RecordedAt,
        stream_key(StreamId),
        Sequence
    }.

stream_key(StreamId) ->
    term_to_binary(StreamId, [compressed, deterministic]).

-spec type_to_binary(es_contract_message:type()) -> binary().
type_to_binary(Type) when is_atom(Type) ->
    atom_to_binary(Type, utf8);
type_to_binary(Type) when is_binary(Type) ->
    Type.

-spec stream_query(stream_id(), es_contract_range:range()) -> {iodata(), [term()]}.
stream_query(StreamId, Range) ->
    From = es_contract_range:lower_bound(Range),
    case es_contract_range:upper_bound(Range) of
        infinity ->
            {
                ?SELECT_EVENTS "WHERE stream_id = $1 AND sequence >= $2 ORDER BY sequence",
                [stream_key(StreamId), From]
            };
        To ->
            {
                ?SELECT_EVENTS
                "WHERE stream_id = $1 AND sequence >= $2 AND sequence < $3 ORDER BY sequence",
                [stream_key(StreamId), From, To]
            }
    end.

global_query(Range) ->
    From = es_contract_range:lower_bound(Range),
    case es_contract_range:upper_bound(Range) of
        infinity ->
            {
                ?SELECT_EVENTS "WHERE position >= $1 ORDER BY position",
                [From]
            };
        To ->
            {
                ?SELECT_EVENTS "WHERE position >= $1 AND position < $2 ORDER BY position",
                [From, To]
            }
    end.

fold_events(Connection, {Sql, Params}, View, FoldFun, Acc) ->
    case epgsql:equery(Connection, Sql, Params) of
        {ok, _Columns, Rows} ->
            fold_rows(Rows, View, FoldFun, Acc);
        {error, Reason} ->
            {error, Reason}
    end.

fold_rows([], _View, _FoldFun, Acc) ->
    {ok, Acc};
fold_rows([Row | Rest], View, FoldFun, Acc) ->
    {Position, Aggregate, Type, RecordedAt, StreamKey, Sequence, Encoded} = Row,
    Columns = {Aggregate, Type, RecordedAt, StreamKey, Sequence},
    case decode_event(Encoded, Columns) of
        {ok, Event} ->
            Index =
                case View of
                    sequence -> Sequence;
                    position -> Position
                end,
            try FoldFun(Event, Index, Acc) of
                Next -> fold_rows(Rest, View, FoldFun, Next)
            catch
                Class:Reason -> {error, {Class, Reason}}
            end;
        {error, Reason} ->
            {error, {corrupted_event, Reason}}
    end.

decode_event(Encoded, Columns) ->
    try binary_to_term(Encoded, [safe, used]) of
        {Event, Used} when Used =:= byte_size(Encoded) ->
            maybe
                ok ?= es_contract_event_envelope:validate(Event),
                case event_columns(Event) of
                    Columns -> {ok, Event};
                    _ -> {error, inconsistent_event_columns}
                end
            end;
        _ ->
            {error, invalid_encoding}
    catch
        error:badarg -> {error, invalid_encoding}
    end.

-spec store_snapshot(pid(), snapshot()) -> ok | {error, {storage_failure, term()}}.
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
            {error, {storage_failure, Reason}}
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
            {error, {storage_failure, Reason}}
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
