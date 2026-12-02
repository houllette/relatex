defmodule Relatex.Admission do
  @moduledoc false
  use GenServer

  alias Relatex.{Error, Native, Sessions}

  @impl true
  def init({source, opts}) do
    Process.flag(:trap_exit, true)

    # The public owner opens the resource so its death triggers native cleanup
    # even if the executor is still unwinding a dirty NIF call.
    with {:ok, state} <- Sessions.open(source, opts) do
      start_executor(state, opts[:max_in_flight])
    end
  end

  defp start_executor(%{handle: handle} = state, limit) do
    case GenServer.start_link(Relatex, {:executor, handle}) do
      {:ok, executor} ->
        {:ok,
         Map.merge(state, %{
           executor: executor,
           limit: limit,
           reservations: %{},
           rejected: 0,
           requests: :gen_server.reqids_new(),
           closing: false
         })}

      {:error, reason} ->
        Native.close(handle)
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(_request, _from, %{closing: true} = state) do
    {:reply, {:error, Error.from_native({:binding, "Relatex owner is closing"})}, state}
  end

  def handle_call({:connect, opts}, _from, state), do: Sessions.connect(state, opts)

  def handle_call(:admission_stats, _from, state) do
    stats = %{max_in_flight: state.limit, in_flight: in_flight(state), rejected: state.rejected}
    {:reply, {:ok, stats}, state}
  end

  def handle_call(:admit, {caller, _}, state) do
    if available?(state) do
      ticket = Process.monitor(caller)
      reservations = Map.put(state.reservations, ticket, caller)
      {:reply, {:ok, self(), ticket}, %{state | reservations: reservations}}
    else
      overloaded(state)
    end
  end

  def handle_call({:submit, ticket, operation}, {caller, _} = from, state) do
    case state.reservations do
      %{^ticket => ^caller} ->
        Process.demonitor(ticket, [:flush])
        # After this handoff the operation owns its slot, even if its caller
        # exits before the executor commits or rolls back.
        submit(operation, from, %{state | reservations: Map.delete(state.reservations, ticket)})

      _ ->
        {:reply, {:error, Error.from_native({:binding, "invalid admission ticket"})}, state}
    end
  end

  def handle_call(:checkout, from, state), do: legacy_submit(:checkout, from, state)

  def handle_call({:query, _, _} = operation, from, state),
    do: legacy_submit(operation, from, state)

  def handle_call({:transaction, _} = operation, from, state),
    do: legacy_submit(operation, from, state)

  def handle_call({:control, _, _} = operation, from, state),
    do: legacy_submit(operation, from, state)

  def handle_call(:stop, from, state) do
    state = Sessions.stop(state)
    requests = :gen_server.send_request(state.executor, :stop, {:stop, from}, state.requests)
    {:noreply, %{state | requests: requests, closing: true}}
  end

  # Older and distributed clients send the original full operation in one call.
  defp legacy_submit(operation, from, state) do
    if available?(state), do: submit(operation, from, state), else: overloaded(state)
  end

  defp available?(state), do: in_flight(state) < state.limit

  defp in_flight(state),
    do: map_size(state.reservations) + :gen_server.reqids_size(state.requests)

  defp overloaded(state) do
    error = %Error{
      code: "Relatex.Overloaded",
      stage: "admission",
      retryable: true,
      message: "Relatex owner reached its max_in_flight limit"
    }

    {:reply, {:error, error}, %{state | rejected: state.rejected + 1}}
  end

  defp submit(:checkout, from, state) do
    operation = {:admitted_checkout, from, self()}
    requests = :gen_server.send_request(state.executor, operation, :scope, state.requests)
    {:noreply, %{state | requests: requests}}
  end

  defp submit(operation, from, state) do
    requests = :gen_server.send_request(state.executor, operation, from, state.requests)
    {:noreply, %{state | requests: requests}}
  end

  @impl true
  def terminate(_reason, state) do
    Sessions.stop(state)
    monitor = Process.monitor(state.executor)

    # Supervisor shutdown and GenServer.stop/1 can bypass our :stop call. Send
    # the close behind submitted work, finish its replies, and wait for the
    # executor before releasing the public owner to its supervisor.
    requests =
      if state.closing do
        state.requests
      else
        :gen_server.send_request(state.executor, :stop, :shutdown, state.requests)
      end

    drain(requests)

    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    end
  end

  defp drain(requests) do
    case :gen_server.receive_response(requests, :infinity, true) do
      {{:reply, reply}, target, remaining} ->
        reply_to(target, reply)
        drain(remaining)

      {{:error, _}, _target, remaining} ->
        drain(remaining)

      :no_request ->
        :ok
    end
  end

  defp reply_to(:scope, :transaction_released), do: :ok
  defp reply_to(:shutdown, _reply), do: :ok
  defp reply_to({:stop, from}, reply), do: GenServer.reply(from, reply)
  defp reply_to(from, reply), do: GenServer.reply(from, reply)

  @impl true
  def handle_info({:DOWN, ticket, :process, _, _}, %{reservations: reservations} = state)
      when is_map_key(reservations, ticket) do
    {:noreply, %{state | reservations: Map.delete(reservations, ticket)}}
  end

  def handle_info({:EXIT, supervisor, reason}, %{sessions: supervisor} = state),
    do: {:stop, {:session_supervisor_exit, reason}, state}

  def handle_info({:EXIT, executor, reason}, %{executor: executor} = state) do
    {:stop, {:executor_exit, reason}, state}
  end

  def handle_info(message, state) do
    case :gen_server.check_response(message, state.requests, true) do
      {{:reply, reply}, {:stop, from}, requests} ->
        GenServer.reply(from, reply)
        {:stop, :normal, %{state | requests: requests}}

      {{:reply, reply}, from, requests} ->
        reply_to(from, reply)
        {:noreply, %{state | requests: requests}}

      {{:error, {reason, _executor}}, _from, requests} ->
        {:stop, {:executor_exit, reason}, %{state | requests: requests}}

      _unrelated ->
        {:noreply, state}
    end
  end
end
