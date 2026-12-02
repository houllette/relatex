defmodule Relatex.Sessions do
  @moduledoc false

  alias Relatex.{Admission, Error, Native}

  def options!(opts, database_opts \\ []) do
    opts =
      Keyword.validate!(
        opts,
        [:name, :namespace, statement_timeout: 5_000, max_in_flight: :infinity] ++ database_opts
      )

    case opts[:max_in_flight] do
      :infinity -> opts
      n when is_integer(n) and n > 0 -> opts
      _ -> raise ArgumentError, "expected max_in_flight to be a positive integer or :infinity"
    end
  end

  def start_link(source, opts) do
    owner = if opts[:max_in_flight] == :infinity, do: Relatex, else: Admission
    GenServer.start_link(owner, {source, opts}, Keyword.take(opts, [:name]))
  end

  def open(:database, opts), do: owner_state(Native.open(opts), nil)

  def open({:session, root_handle}, opts) do
    owner_state(Native.connect(root_handle, opts[:namespace], opts[:statement_timeout]), :session)
  end

  defp owner_state({:ok, handle}, sessions), do: {:ok, %{handle: handle, sessions: sessions}}
  defp owner_state({:error, detail}, _), do: {:error, Error.from_native(detail)}

  def connect(%{sessions: :session} = state, _opts) do
    error = Error.from_native({:binding, "open sessions from the database owner"})
    {:reply, {:error, error}, state}
  end

  def connect(%{sessions: nil} = state, opts) do
    case DynamicSupervisor.start_link(strategy: :one_for_one) do
      {:ok, supervisor} -> connect(%{state | sessions: supervisor}, opts)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def connect(%{sessions: supervisor, handle: handle} = state, opts) do
    child = %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [{:session, handle}, opts]},
      restart: :temporary,
      shutdown: :infinity
    }

    {:reply, DynamicSupervisor.start_child(supervisor, child), state}
  end

  # The database is the supervisor's parent. Awaiting its termination drains
  # each live session and releases registered names before closing the store.
  def stop(%{sessions: supervisor} = state) when is_pid(supervisor) do
    monitor = Process.monitor(supervisor)
    Process.exit(supervisor, :shutdown)

    receive do
      {:DOWN, ^monitor, :process, ^supervisor, _} -> %{state | sessions: nil}
    end
  end

  def stop(state), do: state
end
