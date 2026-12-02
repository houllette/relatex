defmodule Relatex.Transaction do
  @moduledoc """
  A connection checked out for the duration of a `Relatex.with_transaction/2`
  callback. The handle is valid only in the calling process and within the
  callback. Use `Relatex.query/3` to execute statements or `Relatex.rollback/2`
  to abort with a reason.
  """

  alias Relatex.Error

  @opaque t :: %__MODULE__{
            executor: pid(),
            owner: pid(),
            reference: reference()
          }
  @enforce_keys [:executor, :owner, :reference]
  defstruct @enforce_keys

  @active {__MODULE__, :active}
  @rollback_tag {__MODULE__, :rollback}

  @doc false
  def run(%__MODULE__{} = tx, callback) do
    previous = Process.get(@active, [])
    Process.put(@active, [tx | previous])

    try do
      value = callback.(tx)

      case Process.get(tx.reference) do
        {:rollback, reason} -> finish_rollback(tx, reason)
        nil -> with {:ok, bookmark} <- release(tx, :commit), do: {:ok, value, bookmark}
      end
    catch
      :throw, {@rollback_tag, reference} when reference == tx.reference ->
        {:rollback, reason} = Process.get(reference)
        finish_rollback(tx, reason)

      kind, reason ->
        release(tx, :rollback)
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      Process.delete(tx.reference)
      if previous == [], do: Process.delete(@active), else: Process.put(@active, previous)
    end
  end

  @doc false
  def query(tx, cypher, params) do
    with :ok <- active?(tx) do
      case Process.get(tx.reference) do
        {:rollback, _} -> error("transaction has been rolled back")
        nil -> request(tx, {:query, cypher, params})
      end
    end
  end

  @doc false
  def rollback(tx, reason) do
    with :ok <- active?(tx) do
      # Retain the decision even if application code catches the control throw.
      Process.put(tx.reference, Process.get(tx.reference, {:rollback, reason}))
      throw({@rollback_tag, tx.reference})
    end
  end

  @doc false
  def guard_owner(owner, dispatch) do
    case Process.get(@active, []) do
      [] ->
        dispatch.(owner)

      scopes ->
        pid = resolve(owner)

        if Enum.any?(scopes, &(pid == &1.owner or pid == &1.executor)),
          do: error("connection is checked out by this callback; use its transaction handle"),
          else: dispatch.(pid)
    end
  end

  defp resolve(%__MODULE__{executor: pid}), do: pid

  defp resolve(owner) do
    case GenServer.whereis(owner) do
      {name, peer} -> resolve_remote(name, peer)
      nil -> exit({:noproc, {GenServer, :call, [owner]}})
      pid -> pid
    end
  end

  defp resolve_remote(name, peer) do
    case :erpc.call(peer, :erlang, :whereis, [name]) do
      :undefined -> exit({:noproc, {GenServer, :call, [{name, peer}]}})
      pid -> pid
    end
  catch
    :error, {:erpc, :noconnection} ->
      exit({{:nodedown, peer}, {GenServer, :call, [{name, peer}]}})
  end

  defp active?(tx) do
    if tx in Process.get(@active, []),
      do: :ok,
      else: error("transaction handle is outside its callback")
  end

  defp finish_rollback(tx, reason) do
    with :ok <- release(tx, :rollback), do: {:error, reason}
  end

  defp release(tx, action), do: request(tx, {:release, action})

  defp request(%__MODULE__{executor: executor, reference: reference}, operation) do
    GenServer.call(executor, {:transaction_scope, reference, operation}, :infinity)
  catch
    # The owner may have stopped or its node may have disconnected while the
    # user's callback was running. The native connection is no longer available.
    :exit, {reason, {GenServer, :call, _}} ->
      error("transaction connection unavailable: #{inspect(reason)}")
  end

  @doc false
  def error(message), do: {:error, Error.from_native({:binding, message})}
end
