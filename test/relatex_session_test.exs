defmodule Relatex.SessionTest do
  use ExUnit.Case, async: true

  alias Relatex.{Error, Result}

  test "sessions on one in-memory graph see each other's commits and keep their own settings" do
    db = start_supervised!({Relatex, namespace: "system", max_in_flight: 2})
    {:ok, catalog} = Relatex.connect(db, namespace: "system", max_in_flight: 1)

    # A session belongs to the database and survives the caller that requested it.
    {:ok, data} =
      Task.async(fn -> Relatex.connect(db, name: __MODULE__.Data) end) |> Task.await()

    assert {:ok, %{max_in_flight: :infinity}} = Relatex.admission_stats(data)
    assert {:ok, %{max_in_flight: 1}} = Relatex.admission_stats(catalog)
    assert {:ok, %Result{namespace: "system"}} = Relatex.query(catalog, "SHOW DATABASES")
    assert {:ok, %Result{namespace: "neo4j"}} = Relatex.query(data, "CREATE (:Shared)")
    assert :ok = Relatex.set_namespace(catalog, "neo4j")

    assert {:ok, %Result{rows: [[1]]}} =
             Relatex.query(catalog, "MATCH (s:Shared) RETURN count(s)")

    assert {:ok, %Result{namespace: "system"}} = Relatex.query(db, "SHOW DATABASES")

    work = "UNWIND range(1, 1000000) AS x RETURN count(x)"
    assert :ok = Relatex.set_statement_timeout(catalog, 1)

    assert {:error,
            %Error{code: "Neo.ClientError.Transaction.TransactionTimedOutClientConfiguration"}} =
             Relatex.query(catalog, work)

    assert {:ok, %Result{rows: [[1_000_000]]}} = Relatex.query(data, work)

    assert {:ok, %Result{namespace: "neo4j"}} = Relatex.query(data, "CREATE (:Shared)")
    assert :ok = Relatex.stop(catalog)
    assert {:ok, %Result{rows: [[2]]}} = Relatex.query(data, "MATCH (s:Shared) RETURN count(s)")

    assert :ok = Relatex.stop(db)
    refute Process.alive?(data)
    assert Process.whereis(__MODULE__.Data) == nil
  end

  test "session admission stays independent of a full database and sibling" do
    db = start_supervised!({Relatex, max_in_flight: 1})
    {:ok, ^db, _db_ticket} = GenServer.call(db, :admit)
    assert {:ok, held} = Relatex.connect(db, max_in_flight: 1)
    {:ok, ^held, _session_ticket} = GenServer.call(held, :admit)

    assert {:ok, free} = Relatex.connect(db)
    assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.query(db, "RETURN 1")
    assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.query(held, "RETURN 1")
    assert {:ok, %Result{rows: [[42]]}} = Relatex.query(free, "RETURN 42")
    assert :ok = Relatex.stop(db)
    refute Process.alive?(held)
    refute Process.alive?(free)
  end

  test "invalid session opens and loss of a session leave the database and siblings usable" do
    db = start_supervised!(Relatex)
    {:ok, survivor} = Relatex.connect(db, name: __MODULE__.Survivor)

    assert {:error, {:already_started, ^survivor}} =
             Relatex.connect(db, name: __MODULE__.Survivor)

    assert {:error, %Error{gql_status: "42N00"}} = Relatex.connect(db, namespace: "unknown")

    assert {:error, %Error{code: "Relatex.BindingError"}} =
             Relatex.connect(db, statement_timeout: -1)

    assert {:error, %Error{code: "Relatex.BindingError"}} = Relatex.connect(survivor)
    assert_raise ArgumentError, fn -> Relatex.connect(db, max_in_flight: 0) end

    {:ok, lost} = Relatex.connect(db)
    ref = Process.monitor(lost)
    Process.exit(lost, :kill)
    assert_receive {:DOWN, ^ref, :process, ^lost, :killed}, 5_000
    assert {:ok, %Result{}} = Relatex.query(db, "CREATE (:StillAlive)")

    assert {:ok, %Result{rows: [[1]]}} =
             Relatex.query(survivor, "MATCH (n:StillAlive) RETURN count(n)")
  end

  @tag :tmp_dir
  test "sessions on a read-only database inherit its snapshot and engine write fence", %{
    tmp_dir: path
  } do
    writer = start_supervised!({Relatex, database: path})
    assert {:ok, %Result{}} = Relatex.query(writer, "CREATE (:Version)")
    db = start_supervised!({Relatex, database: path, read_only: true}, id: :snapshot)
    assert {:ok, %Result{}} = Relatex.query(writer, "CREATE (:Version)")
    {:ok, session} = Relatex.connect(db)

    assert {:ok, %Result{rows: [[1]]}} =
             Relatex.query(session, "MATCH (n:Version) RETURN count(n)")

    assert {:error, %Error{gql_status: "42N18"}} = Relatex.query(session, "CREATE (:Denied)")
    assert {:error, %Error{gql_status: "42N18"}} = Relatex.checkpoint(session)
    assert :ok = Relatex.stop(session)

    assert {:ok, %Result{rows: [[2]]}} =
             Relatex.query(writer, "MATCH (n:Version) RETURN count(n)")
  end

  @tag :tmp_dir
  test "stopping a database drains submitted session work before reopening the store", %{
    tmp_dir: path
  } do
    db = start_supervised!({Relatex, database: path})
    {:ok, session} = Relatex.connect(db, max_in_flight: 1)
    executor = :sys.get_state(session).executor
    :sys.suspend(executor)
    :erlang.trace(session, true, [:send])

    {write, stop} =
      try do
        write = Task.async(fn -> Relatex.query(session, "CREATE (:Drained)") end)

        assert_receive {:trace, ^session, :send, {:"$gen_call", _, {:query, _, _}}, ^executor},
                       5_000

        stop = Task.async(fn -> Relatex.stop(db) end)
        assert_receive {:trace, ^session, :send, {:"$gen_call", _, :stop}, ^executor}, 5_000
        {write, stop}
      after
        :sys.resume(executor)
      end

    assert {:ok, %Result{}} = Task.await(write)
    assert :ok = Task.await(stop)
    refute Process.alive?(session)
    next = start_supervised!({Relatex, database: path}, id: :next)
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(next, "MATCH (n:Drained) RETURN count(n)")
  end

  @tag :tmp_dir
  @tag :capture_log
  test "abrupt database death closes every session and the same store can reopen", %{
    tmp_dir: path
  } do
    bundle = Path.join(path, "graph.rl")
    {:ok, db} = Relatex.start_link(database: bundle, max_in_flight: 1)
    Process.unlink(db)
    {:ok, first} = Relatex.connect(db)
    {:ok, second} = Relatex.connect(db, max_in_flight: 1)
    assert {:ok, %Result{}} = Relatex.query(second, "CREATE (:Kept)")
    [db_ref, first_ref, second_ref] = Enum.map([db, first, second], &Process.monitor/1)
    Process.exit(db, :kill)
    assert_receive {:DOWN, ^db_ref, :process, ^db, :killed}, 5_000

    reopened = start_supervised!({Relatex, database: bundle})
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(reopened, "MATCH (n:Kept) RETURN count(n)")
    assert_receive {:DOWN, ^first_ref, :process, ^first, _}, 5_000
    assert_receive {:DOWN, ^second_ref, :process, ^second, _}, 5_000
  end
end
