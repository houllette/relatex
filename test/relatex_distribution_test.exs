defmodule Relatex.DistributionTest do
  use ExUnit.Case, async: true

  alias Relatex.Result

  # Bind both throwaway nodes to loopback. The main test VM keeps its original node name.
  @tag timeout: 60_000
  test "query and transaction calls interoperate across the 0.1.0 wire boundary" do
    cookie = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    {old, old_node} = start_peer!("old", cookie)
    {current, _current_node} = start_peer!("current", cookie)

    # Model the complete 0.1.0 request vocabulary for graph operations. The callback
    # deliberately has no :admit clause. Accepted requests run against a real database.
    source = """
    defmodule Release01Owner do
      use GenServer
      def init(:open), do: Relatex.start_link()
      def handle_call({:query, _, _} = msg, _from, db), do: {:reply, GenServer.call(db, msg), db}
      def handle_call({:transaction, _} = msg, _from, db), do: {:reply, GenServer.call(db, msg), db}
    end
    """

    [{Release01Owner, _beam}] = :peer.call(old, Code, :compile_string, [source])

    {:ok, legacy} =
      :peer.call(old, :gen_server, :start, [{:local, :release01}, Release01Owner, :open, []])

    assert {:ok, %Result{}} =
             :peer.call(current, Relatex, :query, [legacy, "CREATE (:WrittenByNew)"])

    assert {:ok, [%Result{rows: [[1]]}], nil} =
             :peer.call(current, Relatex, :transaction, [
               {:release01, old_node},
               [{"MATCH (n:WrittenByNew) RETURN count(n)", %{}}]
             ])

    # The peer control RPC runs in a short-lived process. Detach its owner before returning.
    {bounded, _bindings} =
      :peer.call(current, Code, :eval_string, [
        "{:ok, db} = Relatex.start_link(max_in_flight: 1); Process.unlink(db); db"
      ])

    assert {:ok, %Result{}} =
             :peer.call(old, GenServer, :call, [bounded, {:query, "CREATE (:WrittenByOld)", %{}}])

    assert {:ok, [%Result{rows: [[1]]}], nil} =
             :peer.call(old, GenServer, :call, [
               bounded,
               {:transaction, [{"MATCH (n:WrittenByOld) RETURN count(n)", %{}}]}
             ])
  end

  defp start_peer!(role, cookie) do
    {:ok, control, node} =
      :peer.start(%{
        name: ~c"relatex_#{role}_#{System.pid()}",
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        wait_boot: 12_000,
        args: [
          ~c"+S",
          ~c"2:2",
          ~c"+SDcpu",
          ~c"1",
          ~c"+SDio",
          ~c"1",
          ~c"-kernel",
          ~c"inet_dist_use_interface",
          ~c"{127,0,0,1}",
          ~c"-setcookie",
          String.to_charlist(cookie)
        ]
      })

    on_exit(fn -> :peer.stop(control) end)
    :ok = :peer.call(control, :code, :add_paths, [:code.get_path()])
    {:ok, _} = :peer.call(control, Application, :ensure_all_started, [:elixir])
    {control, node}
  end
end
