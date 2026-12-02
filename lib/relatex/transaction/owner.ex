defmodule Relatex.Transaction.Owner do
  @moduledoc false

  alias Relatex.{Error, Native, Transaction}

  def checkout({caller, _} = from, admission, public, state) do
    case begin_transaction(state) do
      :ok ->
        reference = make_ref()
        monitor = Process.monitor(caller)
        tx = %Transaction{executor: self(), owner: public, reference: reference}

        lease = %{
          reference: reference,
          monitor: monitor,
          caller: caller,
          admission: admission,
          error: nil
        }

        GenServer.reply(from, {:ok, tx})
        {:noreply, Map.put(state, :lease, lease)}

      {:error, error} ->
        GenServer.reply(from, {:error, error})
        release_slot(admission)
        {:noreply, state}
    end
  end

  defp begin_transaction(%{scope_closing: true}),
    do: Transaction.error("Relatex owner is closing")

  defp begin_transaction(state) do
    case Native.begin_tx(state.handle) do
      :ok -> :ok
      {:error, detail} -> {:error, Error.from_native(detail)}
    end
  end

  def query(%{lease: %{error: nil}} = state, cypher, params, run) do
    case run.(state.handle, cypher, params) do
      {:ok, _} = reply -> {:reply, reply, state}
      {:error, error} = reply -> {:reply, reply, put_in(state.lease.error, error)}
    end
  end

  def query(state, _cypher, _params, _run), do: {:reply, {:error, state.lease.error}, state}

  def release(state, action, finish) do
    lease = state.lease
    Process.demonitor(lease.monitor, [:flush])
    state = Map.delete(state, :lease)

    outcome =
      cond do
        lease.error -> {:error, lease.error}
        action == :rollback -> {:error, :rolled_back}
        true -> {:ok, :committed}
      end

    result = finish.(state, outcome)
    release_slot(lease.admission)
    result
  end

  def reply({:ok, :committed, bookmark}), do: {:ok, bookmark}
  def reply({:error, :rolled_back}), do: :ok
  def reply({:error, _} = error), do: error

  defp release_slot(nil), do: :ok
  defp release_slot(from), do: GenServer.reply(from, :transaction_released)

  # During a checkout, put ordinary connection operations in their arrival
  # order. A stop can still revoke an idle callback and drain this queue.
  def defer(state, operation, from) do
    queue = :queue.in({operation, from}, Map.get(state, :scope_queue, :queue.new()))
    Map.put(state, :scope_queue, queue)
  end

  # A supervisor can deliver shutdown directly, after this GenServer already
  # received and deferred ordinary operations. No handle_continue will run
  # during terminate/2. Roll back the lease and finish that accepted work here.
  def shutdown(%{lease: _} = state, finish, dispatch) do
    case release(state, :rollback, finish) do
      {:reply, _reply, state} -> shutdown(state, finish, dispatch)
      {:stop, _reason, _reply, state} -> state
    end
  end

  def shutdown(state, _finish, dispatch),
    do: drain_on_shutdown(Map.put(state, :scope_closing, true), dispatch)

  defp drain_on_shutdown(state, dispatch) do
    case drain(state, dispatch) do
      {:noreply, state, {:continue, :scope_queue}} -> drain_on_shutdown(state, dispatch)
      {:noreply, state} -> state
      {:stop, _reason, state} -> state
    end
  end

  def drain(%{lease: _} = state, _dispatch), do: {:noreply, state}

  def drain(%{scope_queue: queue} = state, dispatch) do
    case :queue.out(queue) do
      {{:value, {operation, from}}, remaining} ->
        case dispatch.(operation, from, %{state | scope_queue: remaining}) do
          {:reply, reply, state} ->
            GenServer.reply(from, reply)
            {:noreply, state, {:continue, :scope_queue}}

          {:noreply, state} ->
            {:noreply, state, {:continue, :scope_queue}}

          {:stop, reason, reply, state} ->
            GenServer.reply(from, reply)
            {:stop, reason, state}
        end

      {:empty, _queue} ->
        {:noreply, Map.delete(state, :scope_queue)}
    end
  end

  def drain(state, _dispatch), do: {:noreply, state}
end
