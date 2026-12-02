defmodule Relatex.LifecycleTest do
  use ExUnit.Case, async: true

  alias Relatex.{Error, Result}

  @tag :tmp_dir
  test "a directory reader sees committed WAL at open and keeps that snapshot", %{tmp_dir: tmp} do
    path = Path.join(tmp, "graph")
    {:ok, writer} = Relatex.start_link(database: path, max_in_flight: 2)
    assert :ok = Relatex.checkpoint(writer)
    manifest = Path.join(path, "manifest.json")
    before_write = File.read!(manifest)
    assert {:ok, _} = Relatex.query(writer, "CREATE (:Event)")
    {:ok, reader} = Relatex.start_link(database: path, read_only: true)
    count = "MATCH (e:Event) RETURN count(e)"
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(reader, count)

    for operation <- [
          fn -> Relatex.query(reader, "CREATE (:Event)") end,
          fn -> Relatex.transaction(reader, [{"CREATE (:Event)", %{}}]) end,
          fn -> Relatex.checkpoint(reader) end
        ] do
      assert {:error, %Error{gql_status: "42N18", retryable: false}} = operation.()
    end

    assert {:ok, _} = Relatex.query(writer, "CREATE (:Event)")
    assert :ok = Relatex.checkpoint(writer)
    assert File.read!(manifest) != before_write
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(reader, count)
    assert :ok = Relatex.stop(reader)
    assert :ok = Relatex.stop(writer)

    reopened = start_supervised!({Relatex, database: path, read_only: true, max_in_flight: 1})
    assert {:ok, %Result{rows: [[2]]}} = Relatex.query(reopened, count)
    assert {:error, %Error{gql_status: "42N18"}} = Relatex.query(reopened, "CREATE (:Event)")
  end

  @tag :tmp_dir
  test "read-only open requires an existing store and bundle readers share a lock", %{
    tmp_dir: tmp
  } do
    for name <- ["missing", "missing.rl"] do
      missing = Path.join(tmp, name)
      assert {:error, %Error{}} = Relatex.start_link(database: missing, read_only: true)
      refute File.exists?(missing)
    end

    path = Path.join(tmp, "shared.rl")
    {:ok, writer} = Relatex.start_link(database: path)
    assert {:ok, _} = Relatex.query(writer, "CREATE (:Bundle)")
    assert {:error, %Error{}} = Relatex.start_link(database: path, read_only: true)
    assert :ok = Relatex.stop(writer)

    {:ok, first} = Relatex.start_link(database: path, read_only: true)
    {:ok, second} = Relatex.start_link(database: path, read_only: true)
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(second, "MATCH (n:Bundle) RETURN count(n)")
    assert :ok = Relatex.stop(first)
    assert {:error, %Error{}} = Relatex.start_link(database: path)
    assert :ok = Relatex.stop(second)

    reopened = start_supervised!({Relatex, database: path})
    assert {:ok, _} = Relatex.query(reopened, "CREATE (:Another)")
  end

  test "namespace controls change the shared session and preserve it on rejection" do
    db = start_supervised!({Relatex, namespace: "system", max_in_flight: 2})
    show = "SHOW DATABASES YIELD name RETURN name"
    assert {:ok, %Result{namespace: "system", rows: rows}} = Relatex.query(db, show)
    assert ["neo4j"] in rows
    assert {:ok, %Result{namespace: "neo4j"}} = Relatex.query(db, "USE neo4j RETURN 1")
    assert {:ok, %Result{namespace: "system"}} = Relatex.query(db, show)

    changer = Task.async(fn -> Relatex.set_namespace(db, "neo4j") end)
    assert :ok = Task.await(changer)
    assert {:error, %Error{gql_status: "42N00"}} = Relatex.set_namespace(db, "unknown")
    assert {:error, %Error{code: "Relatex.BindingError"}} = Relatex.set_namespace(db, nil)

    assert {:ok, [%Result{namespace: "neo4j"}], nil} =
             Relatex.transaction(db, [{"RETURN 1", %{}}])
  end

  test "an engine timeout can be set and cleared on the shared owner" do
    db = start_supervised!({Relatex, statement_timeout: 0})
    statement = "UNWIND range(1, 1000000) AS x RETURN count(x)"
    assert :ok = Relatex.set_statement_timeout(db, 1)
    assert {:error, %Error{code: "Relatex.BindingError"}} = Relatex.set_statement_timeout(db, -1)

    assert {:error,
            %Error{code: "Neo.ClientError.Transaction.TransactionTimedOutClientConfiguration"}} =
             Relatex.query(db, statement)

    assert :ok = Relatex.set_statement_timeout(db, 0)
    assert {:ok, %Result{rows: [[1_000_000]]}} = Relatex.query(db, statement)
  end

  @tag :tmp_dir
  test "invalid startup controls return errors and release an acquired store", %{tmp_dir: tmp} do
    assert {:error, %Error{code: "Relatex.BindingError"}} = Relatex.start_link(read_only: :yes)

    assert {:error, %Error{code: "Relatex.BindingError"}} =
             Relatex.start_link(namespace: <<"x", 0>>)

    assert {:error, %Error{gql_status: "42N00"}} =
             Relatex.start_link(database: tmp, namespace: "unknown")

    {:ok, writer} = Relatex.start_link(database: tmp)
    assert :ok = Relatex.stop(writer)

    db = start_supervised!({Relatex, read_only: true})
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(db, "RETURN 1")
    assert {:error, %Error{gql_status: "42N18"}} = Relatex.query(db, "CREATE (:Denied)")
  end

  test "a full owner refuses checkpoints and configuration changes" do
    db = start_supervised!({Relatex, max_in_flight: 1})
    {:ok, ^db, ticket} = GenServer.call(db, :admit)
    assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.checkpoint(db)
    assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.set_statement_timeout(db, 0)
    assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.set_namespace(db, "system")

    assert {:ok, %Result{namespace: "neo4j"}} =
             GenServer.call(db, {:submit, ticket, {:query, "RETURN 1", %{}}})

    assert :ok = Relatex.checkpoint(db)
  end
end
