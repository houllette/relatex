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
      def handle_call({:query, _, _} = msg, _from, db) do
        {:ok, result} = GenServer.call(db, msg)
        {:reply, {:ok, legacy(result)}, db}
      end
      def handle_call({:transaction, _} = msg, _from, db) do
        {:ok, results, bookmark} = GenServer.call(db, msg)
        {:reply, {:ok, Enum.map(results, &legacy/1), bookmark}, db}
      end
      defp legacy(result), do: Map.take(result, [:__struct__, :columns, :rows, :namespace, :query_type])
    end
    """

    [{Release01Owner, _beam}] = :peer.call(old, Code, :compile_string, [source])

    {:ok, legacy} =
      :peer.call(old, :gen_server, :start, [{:local, :release01}, Release01Owner, :open, []])

    assert {:ok, %Result{stats: nil, elapsed_ms: nil}} =
             :peer.call(current, Relatex, :query, [legacy, "CREATE (:WrittenByNew)"])

    assert {:ok, [%Result{rows: [[1]], notifications: nil, stats: nil}], nil} =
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

  @tag timeout: 60_000
  test "new controls succeed on a current peer and leave an older owner callable" do
    cookie = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    {client, _client_node} = start_peer!("controls_client", cookie)
    {server, server_node} = start_peer!("controls_server", cookie)

    {owner, _bindings} =
      :peer.call(server, Code, :eval_string, [
        "{:ok, db} = Relatex.start_link(max_in_flight: 1, name: :controlled); Process.unlink(db); db"
      ])

    name = {:controlled, server_node}

    assert {:ok, %{max_in_flight: 1, in_flight: 0, rejected: 0}} =
             :peer.call(client, Relatex, :admission_stats, [name])

    assert :ok = :peer.call(client, Relatex, :set_statement_timeout, [owner, 10_000])
    assert :ok = :peer.call(client, Relatex, :stop, [owner])

    # Model the earlier public export table and an owner with no fallback for
    # unknown messages. A failed probe must leave ordinary queries available.
    :peer.call(server, Code, :put_compiler_option, [:ignore_module_conflict, true])

    source = """
    defmodule Relatex do
      use GenServer
      def init(:open), do: {:ok, nil}
      def query(db, cypher, params), do: GenServer.call(db, {:query, cypher, params})
      def handle_call({:query, "RETURN 1", %{}}, _from, state), do: {:reply, :legacy_reply, state}
    end
    """

    [{Relatex, _beam}] = :peer.call(server, Code, :compile_string, [source])

    {:ok, legacy} =
      :peer.call(server, :gen_server, :start, [{:local, :controlled}, Relatex, :open, []])

    for {function, args} <- [
          {:checkpoint, [name]},
          {:set_namespace, [legacy, "neo4j"]},
          {:set_statement_timeout, [name, 5_000]},
          {:admission_stats, [legacy]},
          {:connect, [name, []]},
          {:transaction, [legacy, fn _tx -> :unexpected end]}
        ] do
      assert {:error, %Relatex.Error{code: "Relatex.BindingError", retryable: false}} =
               :peer.call(client, Relatex, function, args)
    end

    assert :legacy_reply = :peer.call(client, Relatex, :query, [name, "RETURN 1"])

    absent = :"relatex_unstarted@127.0.0.1"

    assert {{:nodedown, ^absent}, _} =
             catch_exit(:peer.call(client, Relatex, :admission_stats, [{:missing, absent}]))
  end

  @tag timeout: 60_000
  test "remote callback stays on the calling node and node loss rolls back its work" do
    cookie = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    {client, client_node} = start_peer!("tx_client", cookie)
    {server, server_node} = start_peer!("tx_server", cookie)

    {owner, _} =
      :peer.call(server, Code, :eval_string, [
        "{:ok, owner} = Relatex.start_link(); Process.unlink(owner); owner"
      ])

    {:ok, session} = :peer.call(client, Relatex, :connect, [owner])
    assert node(session) == server_node

    {committed, _} =
      :peer.call(client, Code, :eval_string, [
        """
        Relatex.transaction(session, fn tx ->
          {:ok, _} = Relatex.query(tx, "CREATE (:RemoteCommit)")
          node()
        end)
        """,
        [session: session]
      ])

    assert {:ok, ^client_node, "relate:" <> _} = committed

    {:staged, _} =
      :peer.call(client, Code, :eval_string, [
        """
        ready = self()
        spawn(fn ->
          Relatex.transaction(session, fn tx ->
            {:ok, _} = Relatex.query(tx, "CREATE (:Abandoned)")
            send(ready, :staged)
            receive do
              :finish -> :done
            end
          end)
        end)
        receive do
          :staged -> :staged
        after
          5_000 -> raise "transaction did not start"
        end
        """,
        [session: session]
      ])

    :ok = :peer.stop(client)

    assert {:ok, %Result{rows: [[0]]}} =
             :peer.call(server, Relatex, :query, [session, "MATCH (n:Abandoned) RETURN count(n)"])

    assert {:ok, %Result{rows: [[1]]}} =
             :peer.call(server, Relatex, :query, [owner, "MATCH (n:RemoteCommit) RETURN count(n)"])

    assert :ok = :peer.call(server, Relatex, :stop, [owner])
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

    on_exit(fn -> if Process.alive?(control), do: :peer.stop(control) end)
    :ok = :peer.call(control, :code, :add_paths, [:code.get_path()])
    {:ok, _} = :peer.call(control, Application, :ensure_all_started, [:elixir])
    {control, node}
  end
end
