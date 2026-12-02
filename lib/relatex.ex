defmodule Relatex do
  @moduledoc """
  Embed a Relate property graph in an Elixir application.

  A supervised process owns the database and its connection. Callers can share
  the process. Use a directory to retain the graph across application restarts.

      iex> {:ok, db} = Relatex.start_link()
      iex> {:ok, result} = Relatex.query(db, "RETURN $note AS note", %{"note" => "found it"})
      iex> {result.columns, result.rows, result.namespace, result.query_type}
      {["note"], [["found it"]], "neo4j", "r"}
      iex> Relatex.stop(db)
      :ok
  """
  use GenServer, restart: :transient

  alias Relatex.{Error, Native, Result, Sessions, Transaction}
  alias Relatex.Transaction.Owner, as: Scope

  @type params :: %{optional(String.t()) => term()}
  @type statement :: {String.t(), params()}
  @type option ::
          {:database, String.t()}
          | {:read_only, boolean()}
          | {:namespace, String.t() | nil}
          | {:statement_timeout, non_neg_integer()}
          | {:max_in_flight, pos_integer() | :infinity}
          | {:name, GenServer.name()}

  @doc """
  Opens a database and starts its linked owner process.

  Options:

    * `:database` — a local directory, `.rl` file or `":memory:"` (default).
      An empty string also opens an in-memory store.
    * `:read_only` — open a frozen snapshot and let Relate reject writes.
      Defaults to `false`. A directory snapshot can open beside a writer.
      Reopen the reader to see later commits. A `.rl` reader shares its file
      with other readers and requires the writer to close first.
    * `:namespace` — initial session namespace. Defaults to `nil`, which
      connects to the engine default (`"neo4j"`).
    * `:statement_timeout` — per-statement engine deadline in milliseconds,
      default 5,000. Set to zero to clear the deadline. Time spent waiting in
      the owner's mailbox is outside this deadline.
    * `:max_in_flight` — maximum number of outstanding queries, transaction
      batches, checkpoints and setters, including the operation running.
      A positive integer enables admission control. The default is `:infinity`.
      A full owner immediately returns a
      retryable `"Relatex.Overloaded"` error before accepting the operation.
    * `:name` — an optional GenServer registration name.

  Place `{Relatex, database: "./agent-graph", name: MyGraph}` in a supervision tree.
  Its child spec uses `:transient` restart. After an abnormal exit the replacement
  owner reopens the durable graph. An in-memory store starts empty for each owner.
  Engine failures during startup return `{:error, %Relatex.Error{}}`.
  """
  @spec start_link(opts :: [option()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    opts = Sessions.options!(opts, database: ":memory:", read_only: false)
    Sessions.start_link(:database, opts)
  end

  @typedoc "Options for a new connection to an open database."
  @type session_option ::
          {:namespace, String.t() | nil}
          | {:statement_timeout, non_neg_integer()}
          | {:max_in_flight, pos_integer() | :infinity}
          | {:name, GenServer.name()}

  @doc """
  Opens an independent session on the same live database and returns its owner pid.

  A session shares the graph (including an in-memory graph) and its access mode.
  Its namespace, statement timeout and admission limit have independent defaults
  of `"neo4j"`, 5,000 ms and `:infinity`. Pass a `:name` to register the session
  on the database's node. The database supervises the session for its lifetime.
  Use `stop/1` to close it early. Stopping the database also closes its sessions.
  """
  @spec connect(db :: GenServer.server(), opts :: [session_option()]) :: GenServer.on_start()
  def connect(db, opts \\ []) do
    opts = Sessions.options!(opts)
    Relatex.Control.call(db, :connect, [opts], &GenServer.call(&1, {:connect, opts}, :infinity))
  end

  @doc """
  Runs a single auto-commit statement. Bind parameters by binary key.

  Parameters support nil, booleans, signed 64-bit integers, floats, UTF-8
  binaries, lists and string-keyed maps. Unknown atoms and overflowing integers
  return an error. Temporal, duration, point and vector values accept the
  tagged tuples returned in `Relatex.Result`. When a zone name is present,
  Relate resolves the wall time in that zone. To distinguish the two occurrences
  of a daylight-saving overlap, bind explicit-offset, region-qualified text to
  `datetime($text)`. Bind an entity's identifier
  and match it in Cypher when referring to an existing node or relationship.
  An error with stage `"decode"` can follow a committed write. To require
  successful result conversion before committing, use `transaction/2`.
  """
  @spec query(
          db :: GenServer.server() | Transaction.t(),
          cypher :: String.t(),
          params :: params()
        ) ::
          {:ok, Result.t()} | {:error, Error.t()}
  def query(db, cypher, params \\ %{})

  def query(%Transaction{} = tx, cypher, params), do: Transaction.query(tx, cypher, params)

  def query(db, cypher, params) do
    call(db, {:query, cypher, params})
  end

  @doc """
  Runs an ordered list of `{cypher, params}` pairs or a one-argument callback
  in one transaction. With a callback this is equivalent to
  `with_transaction/2`: use the transaction handle to make decisions from
  intermediate results.

  The owner executes the complete batch before serving another caller.
  Success returns the statement results and the engine's commit bookmark,
  which is `nil` when the transaction committed no writes. A failed statement
  rolls back the preceding writes and returns its error.
  """
  @spec transaction(db :: GenServer.server(), statements :: [statement()]) ::
          {:ok, [Result.t()], String.t() | nil} | {:error, Error.t()}
  @spec transaction(db :: GenServer.server(), callback :: (Transaction.t() -> value)) ::
          {:ok, value, String.t() | nil} | {:error, term()}
        when value: var
  def transaction(db, callback) when is_function(callback, 1), do: with_transaction(db, callback)

  def transaction(%Transaction{}, _statements),
    do: Transaction.error("nested transaction on the same connection")

  def transaction(db, statements) do
    call(db, {:transaction, statements})
  end

  @doc """
  Runs a callback in the calling process with exclusive use of one connection.

  Pass the supplied transaction handle to `query/3`. A normal return commits
  and yields `{:ok, callback_value, bookmark_or_nil}`. A query failure rolls
  back even if the callback ignores it. `rollback/2` aborts explicitly.
  An exception, throw or exit rolls back and propagates to the caller.
  Caller death, disconnection and owner shutdown also release the connection.
  The entire callback holds one admission slot. Its handle is process-bound
  and expires on return. Use another session for independently nested work.
  """
  @spec with_transaction(db :: GenServer.server(), callback :: (Transaction.t() -> value)) ::
          {:ok, value, String.t() | nil} | {:error, term()}
        when value: var
  def with_transaction(%Transaction{}, _callback),
    do: Transaction.error("nested transaction on the same connection")

  def with_transaction(db, callback) when is_function(callback, 1) do
    with {:ok, tx} <-
           Relatex.Control.call(db, :with_transaction, [callback], &call(&1, :checkout)) do
      Transaction.run(tx, callback)
    end
  end

  @doc "Aborts the calling transaction callback and returns `{:error, reason}` from the transaction."
  @spec rollback(tx :: Transaction.t(), reason :: term()) :: no_return() | {:error, Error.t()}
  def rollback(%Transaction{} = tx, reason), do: Transaction.rollback(tx, reason)

  @doc """
  Asks Relate to checkpoint the owner's database. Returns after the engine finishes.
  The checkpoint uses one admission slot. A read-only owner returns an engine error.
  """
  @spec checkpoint(db :: GenServer.server()) :: :ok | {:error, Error.t()}
  def checkpoint(db), do: control(db, :checkpoint, [])

  @doc """
  Changes the default namespace for subsequent statements from every caller of this owner.

  A statement can still select a different namespace with `USE`. The owner applies
  the change between operations, so a transaction keeps its namespace through commit.
  Restarting the owner restores its startup namespace.
  """
  @spec set_namespace(db :: GenServer.server(), namespace :: String.t()) ::
          :ok | {:error, Error.t()}
  def set_namespace(db, namespace), do: control(db, :set_namespace, [namespace])

  @doc """
  Sets the engine deadline, in milliseconds, for subsequent statements from every
  caller of this owner. Zero clears it. A running statement or transaction
  finishes before the change takes effect. Restart restores the startup value.
  """
  @spec set_statement_timeout(db :: GenServer.server(), timeout_ms :: non_neg_integer()) ::
          :ok | {:error, Error.t()}
  def set_statement_timeout(db, timeout_ms), do: control(db, :set_statement_timeout, [timeout_ms])

  defp control(db, function, args) do
    Relatex.Control.call(db, function, args, &call(&1, {:control, function, args}))
  end

  @typedoc "Admission counters for the current owner process."
  @type admission_stats :: %{
          max_in_flight: pos_integer() | :infinity,
          in_flight: non_neg_integer() | :untracked,
          rejected: non_neg_integer()
        }

  @doc """
  Reads the owner's admission counters without consuming a slot.

  A finite owner counts reservations and submitted operations until the executor
  replies. `rejected` counts attempts refused because the limit was reached
  since this owner started. A bounded owner can answer while its executor is
  busy. An unbounded owner answers in mailbox order and returns `:untracked` for
  `in_flight` and zero refusals.
  """
  @spec admission_stats(db :: GenServer.server()) ::
          {:ok, admission_stats()} | {:error, Error.t()}
  def admission_stats(db) do
    Relatex.Control.call(
      db,
      :admission_stats,
      [],
      &GenServer.call(&1, :admission_stats, :infinity)
    )
  end

  @doc "Closes the connection and database and stops the owner process."
  @spec stop(db :: GenServer.server()) :: :ok | {:error, Error.t()}
  def stop(db), do: Transaction.guard_owner(db, &do_stop/1)

  defp do_stop(db) do
    case GenServer.whereis(db) do
      nil -> GenServer.call(db, :stop, :infinity)
      owner -> stop_owner(owner)
    end
  end

  defp stop_owner(owner) do
    monitor = Process.monitor(owner)

    try do
      with :ok <- GenServer.call(owner, :stop, :infinity) do
        # A bounded owner may still be terminating after the executor closes.
        # Wait until its registered name can be reused by the next owner.
        receive do
          {:DOWN, ^monitor, :process, _, _} -> :ok
        end
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  # Keep the operation in the caller until the owner admits it. Pin the second
  # call to that pid even when the public name is re-registered during restart.
  @unbounded_owner {__MODULE__, :unbounded_owner}
  defp call(db, operation), do: Transaction.guard_owner(db, &do_call(&1, operation))

  defp do_call(db, operation) do
    owner = GenServer.whereis(db)

    # One hint per caller. Names are resolved before using it, since a new
    # process under the same name may have a different admission policy.
    case owner do
      pid when is_pid(pid) and node(pid) == node() ->
        if Process.get(@unbounded_owner) == pid do
          GenServer.call(pid, operation, :infinity)
        else
          admit(pid, operation)
        end

      other ->
        # Keep the published query/transaction envelope across BEAM nodes.
        # A peer can run another Relatex version during a rolling upgrade.
        reply = GenServer.call(other || db, operation, :infinity)
        normalize_remote_reply(reply)
    end
  end

  defp normalize_remote_reply({:ok, %Result{} = result}), do: {:ok, upgrade_result(result)}

  defp normalize_remote_reply({:ok, results, bookmark}) when is_list(results),
    do: {:ok, Enum.map(results, &upgrade_result/1), bookmark}

  defp normalize_remote_reply(reply), do: reply

  defp upgrade_result(result), do: struct(Result, Map.from_struct(result))

  defp admit(db, operation) do
    case GenServer.call(db, :admit, :infinity) do
      {:ok, owner} ->
        Process.put(@unbounded_owner, owner)
        GenServer.call(owner, operation, :infinity)

      {:ok, owner, ticket} ->
        GenServer.call(owner, {:submit, ticket, operation}, :infinity)

      {:error, error} ->
        {:error, error}
    end
  end

  @impl true
  def init({:executor, handle}) do
    Process.flag(:trap_exit, true)
    {:ok, %{handle: handle, sessions: :session}}
  end

  def init({source, opts}) do
    Process.flag(:trap_exit, true)

    Sessions.open(source, opts)
  end

  @impl true
  def handle_call(
        {:transaction_scope, ref, {:query, cypher, params}},
        {caller, _},
        %{lease: %{reference: ref, caller: caller}} = state
      ),
      do: Scope.query(state, cypher, params, &run_query/3)

  def handle_call(
        {:transaction_scope, ref, {:release, action}},
        {caller, _},
        %{lease: %{reference: ref, caller: caller}} = state
      )
      when action in [:commit, :rollback] do
    case Scope.release(state, action, &finish_batch/2) do
      {:reply, reply, state} -> {:reply, Scope.reply(reply), state, {:continue, :scope_queue}}
      {:stop, reason, reply, state} -> {:stop, reason, Scope.reply(reply), state}
    end
  end

  def handle_call({:transaction_scope, _, _}, _from, state),
    do: {:reply, Transaction.error("transaction handle is outside its callback"), state}

  def handle_call(:stop, from, %{lease: _} = state) do
    state = state |> Map.put(:scope_closing, true) |> Scope.defer(:stop, from)
    abandon_scope(state)
  end

  def handle_call(op, from, %{lease: _} = state)
      when op == :checkout or
             (is_tuple(op) and elem(op, 0) in [:query, :transaction, :control, :admitted_checkout]),
      do: {:noreply, Scope.defer(state, op, from)}

  def handle_call(:checkout, from, state), do: Scope.checkout(from, nil, self(), state)

  def handle_call({:admitted_checkout, client, public}, admission, state),
    do: Scope.checkout(client, admission, public, state)

  def handle_call({:connect, opts}, _from, state), do: Sessions.connect(state, opts)

  def handle_call(:admission_stats, _from, handle) do
    {:reply, {:ok, %{max_in_flight: :infinity, in_flight: :untracked, rejected: 0}}, handle}
  end

  def handle_call(:admit, _from, handle), do: {:reply, {:ok, self()}, handle}

  def handle_call({:query, cypher, params}, _from, state),
    do: {:reply, run_query(state.handle, cypher, params), state}

  def handle_call({:control, function, args}, _from, %{handle: handle} = state) do
    result =
      case {function, args} do
        {:checkpoint, []} -> Native.checkpoint(handle)
        {:set_namespace, [name]} -> Native.set_namespace(handle, name)
        {:set_statement_timeout, [ms]} -> Native.set_statement_timeout(handle, ms)
      end

    case result do
      :ok -> {:reply, :ok, state}
      {:error, detail} -> {:reply, {:error, Error.from_native(detail)}, state}
    end
  end

  def handle_call({:transaction, statements}, _from, %{handle: handle} = state) do
    case Native.begin_tx(handle) do
      :ok -> finish_batch(state, run_batch(handle, statements, []))
      {:error, detail} -> {:reply, {:error, Error.from_native(detail)}, state}
    end
  end

  def handle_call(:stop, _from, state) do
    Sessions.stop(state)

    reply =
      case Native.close(state.handle) do
        :ok -> :ok
        {:error, detail} -> {:error, Error.from_native(detail)}
      end

    {:stop, :normal, reply, nil}
  end

  @impl true
  def handle_continue(:scope_queue, state), do: Scope.drain(state, &handle_call/3)

  @impl true
  def handle_info({:DOWN, monitor, :process, _, _}, %{lease: %{monitor: monitor}} = state),
    do: abandon_scope(state)

  def handle_info({:EXIT, supervisor, reason}, %{sessions: supervisor} = state),
    do: {:stop, {:session_supervisor_exit, reason}, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, nil), do: :ok

  def terminate(reason, state) do
    state =
      if reason in [:normal, :shutdown] or match?({:shutdown, _}, reason),
        do: Scope.shutdown(state, &finish_batch/2, &handle_call/3),
        else: state

    if state do
      Sessions.stop(state)
      Native.close(state.handle)
    end
  end

  defp abandon_scope(state) do
    case Scope.release(state, :rollback, &finish_batch/2) do
      {:reply, _reply, state} -> {:noreply, state, {:continue, :scope_queue}}
      {:stop, reason, _reply, state} -> {:stop, reason, state}
    end
  end

  defp run_query(handle, cypher, params) when is_binary(cypher) and is_non_struct_map(params) do
    case Native.query(handle, cypher, params) do
      {:ok, fields} ->
        Result.from_native(fields)

      {:error, detail} ->
        {:error, Error.from_native(detail)}
    end
  end

  defp run_query(_handle, _cypher, _params),
    do: {:error, Error.from_native({:binding, "expected a Cypher binary and a parameter map"})}

  defp run_batch(_handle, [], results), do: {:ok, Enum.reverse(results)}

  defp run_batch(handle, [{cypher, params} | rest], results) do
    with {:ok, result} <- run_query(handle, cypher, params) do
      run_batch(handle, rest, [result | results])
    end
  end

  defp run_batch(_handle, _statements, _results),
    do: {:error, Error.from_native({:binding, "expected a list of {cypher, params} pairs"})}

  defp finish_batch(state, {:ok, results}) do
    case Native.commit_tx(state.handle) do
      {:ok, bookmark} -> {:reply, {:ok, results, bookmark}, state}
      {:error, detail} -> abort_batch(state, Error.from_native(detail), :commit)
    end
  end

  defp finish_batch(state, {:error, error}), do: abort_batch(state, error, :statement)

  defp abort_batch(state, error, phase) do
    case recover_connection(state.handle, phase) do
      :ok ->
        {:reply, {:error, error}, state}

      {:error, detail} ->
        # Release a connection whose transaction state cannot be confirmed.
        {:stop, {:rollback_failed, Error.from_native(detail)}, {:error, error}, state}
    end
  end

  defp recover_connection(handle, :statement), do: Native.rollback_tx(handle)

  defp recover_connection(handle, :commit) do
    # A commit can fail before it consumes the transaction or during the
    # subsequent flush. The C ABI exposes both through the same error channel.
    case Native.rollback_tx(handle) do
      :ok ->
        :ok

      {:error, _detail} ->
        # A successful empty transaction confirms this connection is idle.
        with :ok <- Native.begin_tx(handle), do: Native.rollback_tx(handle)
    end
  end
end
