defmodule Relatex.Control do
  @moduledoc false

  alias Relatex.Error

  # Older peers have no catch-all handle_call callback. Check the peer's API
  # before sending an operation that first appeared in a later release.
  @spec call(
          db :: GenServer.server(),
          function :: atom(),
          args :: list(),
          dispatch :: (GenServer.server() -> result)
        ) :: result | {:error, Error.t()}
        when result: var
  def call(db, function, args, dispatch) do
    Relatex.Transaction.guard_owner(db, &route(&1, function, args, dispatch))
  end

  defp route(db, function, args, dispatch) do
    case GenServer.whereis(db) do
      pid when is_pid(pid) and node(pid) != node() ->
        remote_call(pid, node(pid), function, length(args) + 1, dispatch)

      {_name, peer} = owner when peer != node() ->
        remote_call(owner, peer, function, length(args) + 1, dispatch)

      local ->
        dispatch.(local || db)
    end
  end

  defp remote_call(owner, peer, function, arity, dispatch) do
    if :erpc.call(peer, :erlang, :function_exported, [Relatex, function, arity]) do
      dispatch.(owner)
    else
      message = "remote Relatex does not support #{function}/#{arity}"
      {:error, Error.from_native({:binding, message})}
    end
  catch
    :error, {:erpc, :noconnection} -> exit({{:nodedown, peer}, {Relatex, function, arity}})
  end
end
