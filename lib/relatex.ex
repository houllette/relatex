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

  alias Relatex.{Admission, Error, Native, Result}

  @type params :: %{optional(String.t()) => term()}
  @type statement :: {String.t(), params()}
  @type option ::
          {:database, String.t()}
          | {:statement_timeout, non_neg_integer()}
          | {:max_in_flight, pos_integer() | :infinity}
          | {:name, GenServer.name()}

  @doc """
  Opens a database and starts its linked owner process.

  Options:

    * `:database` — a local directory, `.rl` file or `":memory:"` (default).
      An empty string also opens an in-memory store.
    * `:statement_timeout` — per-statement engine deadline in milliseconds,
      default 5,000. Set to zero to clear the deadline. Time spent waiting in
      the owner's mailbox is outside this deadline.
    * `:max_in_flight` — maximum number of outstanding queries and transaction
      batches, including the one running. A positive integer enables admission
      control. The default is `:infinity`. A full owner immediately returns a
      retryable `"Relatex.Overloaded"` error before accepting the operation.
    * `:name` — an optional GenServer registration name.

  Place `{Relatex, database: "./agent-graph", name: MyGraph}` in a supervision tree.
  Its child spec uses `:transient` restart. After an abnormal exit the replacement
  owner reopens the durable graph. An in-memory store starts empty for each owner.
  Engine failures during startup return `{:error, %Relatex.Error{}}`.
  """
  @spec start_link(opts :: [option()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    opts =
      Keyword.validate!(opts, [
        :name,
        database: ":memory:",
        statement_timeout: 5_000,
        max_in_flight: :infinity
      ])

    module =
      case opts[:max_in_flight] do
        :infinity -> __MODULE__
        n when is_integer(n) and n > 0 -> Admission
        _ -> raise ArgumentError, "expected max_in_flight to be a positive integer or :infinity"
      end

    GenServer.start_link(module, opts, Keyword.take(opts, [:name]))
  end

  @doc """
  Runs a single auto-commit statement. Bind parameters by binary key.

  Parameters support nil, booleans, signed 64-bit integers, floats, UTF-8
  binaries, lists and string-keyed maps. Unknown atoms and overflowing integers
  return an error. Use Cypher constructors for graph and temporal parameters.
  An error with stage `"decode"` can follow a committed write. To require
  successful result conversion before committing, use `transaction/2`.
  """
  @spec query(db :: GenServer.server(), cypher :: String.t(), params :: params()) ::
          {:ok, Result.t()} | {:error, Error.t()}
  def query(db, cypher, params \\ %{}) do
    call(db, {:query, cypher, params})
  end

  @doc """
  Runs an ordered list of `{cypher, params}` pairs in one transaction.

  The owner executes the complete batch before serving another caller.
  Success returns the statement results and the engine's commit bookmark,
  which is `nil` when the transaction committed no writes. A failed statement
  rolls back the preceding writes and returns its error.
  """
  @spec transaction(db :: GenServer.server(), statements :: [statement()]) ::
          {:ok, [Result.t()], String.t() | nil} | {:error, Error.t()}
  def transaction(db, statements) do
    call(db, {:transaction, statements})
  end

  @doc "Closes the connection and database and stops the owner process."
  @spec stop(db :: GenServer.server()) :: :ok | {:error, Error.t()}
  def stop(db) do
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
  defp call(db, operation) do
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
        GenServer.call(other || db, operation, :infinity)
    end
  end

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
    {:ok, handle}
  end

  def init(opts) do
    Process.flag(:trap_exit, true)

    case Native.open(opts[:database], opts[:statement_timeout]) do
      {:ok, handle} -> {:ok, handle}
      {:error, detail} -> {:error, Error.from_native(detail)}
    end
  end

  @impl true
  def handle_call(:admit, _from, handle), do: {:reply, {:ok, self()}, handle}

  def handle_call({:query, cypher, params}, _from, handle),
    do: {:reply, run_query(handle, cypher, params), handle}

  def handle_call({:transaction, statements}, _from, handle) do
    case Native.begin_tx(handle) do
      :ok -> finish_batch(handle, run_batch(handle, statements, []))
      {:error, detail} -> {:reply, {:error, Error.from_native(detail)}, handle}
    end
  end

  def handle_call(:stop, _from, handle) do
    reply =
      case Native.close(handle) do
        :ok -> :ok
        {:error, detail} -> {:error, Error.from_native(detail)}
      end

    {:stop, :normal, reply, nil}
  end

  @impl true
  def terminate(_reason, nil), do: :ok
  def terminate(_reason, handle), do: Native.close(handle)

  defp run_query(handle, cypher, params) when is_binary(cypher) and is_non_struct_map(params) do
    case Native.query(handle, cypher, params) do
      {:ok, columns, rows, namespace, query_type} ->
        {:ok, %Result{columns: columns, rows: rows, namespace: namespace, query_type: query_type}}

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

  defp finish_batch(handle, {:ok, results}) do
    case Native.commit_tx(handle) do
      {:ok, bookmark} -> {:reply, {:ok, results, bookmark}, handle}
      {:error, detail} -> abort_batch(handle, Error.from_native(detail), :commit)
    end
  end

  defp finish_batch(handle, {:error, error}), do: abort_batch(handle, error, :statement)

  defp abort_batch(handle, error, phase) do
    case recover_connection(handle, phase) do
      :ok ->
        {:reply, {:error, error}, handle}

      {:error, detail} ->
        # Release a connection whose transaction state cannot be confirmed.
        {:stop, {:rollback_failed, Error.from_native(detail)}, {:error, error}, handle}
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
