defmodule RelatexTest do
  use ExUnit.Case, async: true
  doctest Relatex

  alias Relatex.{Error, Result}

  test "binding preserves nested types, NULs, user keys, column order and integer precision" do
    db = start_supervised!(Relatex)
    payload = %{"label" => "O'Brien λ", "flags" => [nil, true, false], "nul" => <<"a", 0, "b">>}
    large = 9_007_199_254_740_993
    params = %{"nested" => [payload, [1.25]], "large" => large}

    assert {:ok,
            %Result{
              columns: ["nested", "large"],
              rows: [[[^payload, [1.25]], ^large]],
              namespace: "neo4j",
              query_type: "r"
            }} = Relatex.query(db, "RETURN $nested AS nested, $large AS large", params)

    assert {:ok, %Result{columns: ["n"], rows: []}} =
             Relatex.query(db, "MATCH (n:Absent) RETURN n")
  end

  test "routed result reports the actual namespace" do
    db = start_supervised!(Relatex)

    assert {:ok, %Result{namespace: "system", rows: rows}} =
             Relatex.query(db, "USE system SHOW DATABASES YIELD name RETURN name")

    assert ["neo4j"] in rows
  end

  @tag :tmp_dir
  test "agent evidence persists across a graceful close and reopen", %{tmp_dir: tmp} do
    path = Path.join(tmp, "agent-graph")
    {:ok, db} = Relatex.start_link(database: path)

    assert {:ok, %Result{query_type: "w"}} =
             Relatex.query(
               db,
               """
               CREATE (:Observation {note: $note})-[:SUPPORTED_BY]->(:ToolCall {name: $tool})
               """,
               %{"note" => "saw λ", "tool" => "read_fixture"}
             )

    assert :ok = Relatex.stop(db)
    reopened = start_supervised!({Relatex, database: path})

    assert {:ok, %Result{rows: [[node, edge, tool, {:path, %{elements: elements}}]]}} =
             Relatex.query(reopened, """
             MATCH p = (o:Observation)-[e:SUPPORTED_BY]->(t:ToolCall)
             RETURN o, e, t, p
             """)

    assert {:node, %{id: obs_id, labels: ["Observation"], properties: %{"note" => "saw λ"}}} =
             node

    assert {:node, %{id: tool_id, properties: %{"name" => "read_fixture"}}} = tool
    assert {:relationship, %{type: "SUPPORTED_BY", start_id: ^obs_id, end_id: ^tool_id}} = edge
    assert elements == [node, edge, tool]
  end

  test "failed statements and invalid parameters preserve the connection" do
    db = start_supervised!(Relatex)

    assert {:error,
            %Error{
              code: "Neo.ClientError.Statement.ArithmeticError",
              gql_status: "22G03",
              stage: "runtime",
              retryable: false
            }} = Relatex.query(db, "RETURN 1 / 0")

    for params <- [
          %{unexpected_atom: 5},
          %{"value" => 9_223_372_036_854_775_808},
          %{"value" => {:bad, :tuple}}
        ] do
      assert {:error, %Error{}} = Relatex.query(db, "RETURN $value", params)
    end

    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(db, "RETURN 1")
  end

  test "binding and ABI failures remain distinguishable" do
    db = start_supervised!(Relatex)

    assert {:error, %Error{stage: "internal", retryable: false}} =
             Relatex.query(db, <<"RETURN ", 255>>)

    assert {:error, %Error{code: "Relatex.BindingError", stage: "binding"}} =
             Relatex.query(db, :invalid, %{})

    assert {:error, %Error{code: "Relatex.BindingError"}} =
             Relatex.query(db, "RETURN 1", ["not a map"])

    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(db, "RETURN 1")
  end

  test "parameter nesting and key limits return errors before writing" do
    db = start_supervised!(Relatex)
    nested = Enum.reduce(1..64, 1, fn _, acc -> [acc] end)

    assert {:ok, %Result{rows: [[^nested]]}} =
             Relatex.query(db, "RETURN $value", %{"value" => nested})

    for params <- [
          %{"value" => [nested]},
          %{String.duplicate("x", 4097) => 1},
          %{<<"x", 0, "y">> => 1},
          %{"value" => [1 | :improper]}
        ] do
      assert {:error, %Error{code: "Relatex.BindingError"}} =
               Relatex.query(db, "CREATE (:Unexpected)", params)
    end

    assert {:ok, %Result{rows: [[0]]}} = Relatex.query(db, "MATCH (u:Unexpected) RETURN count(u)")
  end

  test "a decode error preserves an auto-commit write and rolls back an explicit batch" do
    db = start_supervised!(Relatex)
    nested = Enum.reduce(1..64, 1, fn _, value -> [value] end)
    statement = "CREATE (:Evidence) RETURN [$n]"
    params = %{"n" => nested}

    assert {:error, %Error{code: "Relatex.DecodeError", stage: "decode", retryable: false}} =
             Relatex.query(db, statement, params)

    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(db, "MATCH (e:Evidence) RETURN count(e)")

    assert {:error, %Error{code: "Relatex.DecodeError", stage: "decode"}} =
             Relatex.transaction(db, [{"CREATE (:Evidence)", %{}}, {statement, params}])

    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(db, "MATCH (e:Evidence) RETURN count(e)")
  end

  test "invalid options explain the startup failure" do
    assert {:error, %Error{code: "Relatex.BindingError"}} =
             Relatex.start_link(statement_timeout: -1)

    assert {:error, %Error{code: "Relatex.BindingError"}} =
             Relatex.start_link(database: <<"a", 0, "b">>)

    assert_raise ArgumentError, fn -> Relatex.start_link(unknown: true) end
  end

  @tag :tmp_dir
  test "supervisor shutdown releases an open durable store", %{tmp_dir: tmp} do
    db = start_supervised!({Relatex, database: tmp})
    assert {:ok, %Result{}} = Relatex.query(db, "CREATE (:Checkpoint)")
    assert :ok = stop_supervised(Relatex)

    reopened = start_supervised!({Relatex, database: tmp})

    assert {:ok, %Result{rows: [[1]]}} =
             Relatex.query(reopened, "MATCH (n:Checkpoint) RETURN count(n)")
  end

  @tag :tmp_dir
  test "a supervised owner can reopen a durable graph after an untrappable exit", %{tmp_dir: tmp} do
    opts = [database: tmp]
    parent = self()

    start = fn ->
      with {:ok, db} = reply <- Relatex.start_link(opts) do
        send(parent, {:opened, db})
        reply
      end
    end

    child = %{Relatex.child_spec(opts) | start: {:erlang, :apply, [start, []]}}

    # ExUnit's own supervisor has a generous restart budget. Exercise a normal
    # OTP supervision tree with its default three restarts per five seconds.
    supervisor =
      start_supervised!(%{
        id: :database_supervisor,
        type: :supervisor,
        restart: :temporary,
        start: {Supervisor, :start_link, [[child], [strategy: :one_for_one]]}
      })

    assert_receive {:opened, db}
    assert {:error, %Error{}} = Relatex.start_link(opts)
    assert {:ok, %Result{}} = Relatex.query(db, "CREATE (:Retained)")
    Process.exit(db, :kill)

    assert_receive {:opened, replacement}, 5_000
    assert Process.alive?(supervisor)
    assert replacement != db

    assert {:ok, %Result{rows: [[1]]}} =
             Relatex.query(replacement, "MATCH (n:Retained) RETURN count(n)")
  end

  test "temporals retain wall time, time zone and nanosecond precision" do
    db = start_supervised!(Relatex)

    assert {:ok, %Result{rows: [[date, time, local_time, datetime, local_datetime, duration]]}} =
             Relatex.query(db, """
             RETURN date('2026-01-02'), time('09:30:04.123456789+01:00'),
                    localtime('09:30:04.123456789'),
                    datetime({year: 2026, month: 11, day: 4, timezone: 'Europe/Berlin'}),
                    localdatetime('2026-01-02T09:30:04.123456789'), duration('P1Y2M')
             """)

    assert date == {:date, %{year: 2026, month: 1, day: 2}}
    assert {:time, %{hour: 9, nanosecond: 123_456_789, offset_seconds: 3600, zone: ""}} = time
    assert {:local_time, %{second: 4, nanosecond: 123_456_789}} = local_time

    assert {:datetime, %{year: 2026, day: 4, zone: "Europe/Berlin", offset_seconds: 3600}} =
             datetime

    assert {:local_datetime, %{day: 2, hour: 9, nanosecond: 123_456_789}} = local_datetime
    assert duration == {:duration, %{months: 14, days: 0, seconds: 0, nanoseconds: 0}}
  end

  test "point and vector coordinates preserve their component types" do
    db = start_supervised!(Relatex)

    assert {:ok, %Result{rows: [[point, ivec, fvec, nonfinite]]}} =
             Relatex.query(
               db,
               """
               RETURN point({x: 1.0, y: 2.0, z: 3.0}), vector([1, -2], 2, INTEGER8),
                      vector([1.5, 0.0], 2, FLOAT32), $floats
               """,
               %{"floats" => [{:float, :nan}, {:float, :infinity}, {:float, :negative_infinity}]}
             )

    assert point == {:point, %{srid: 9157, coordinates: [1.0, 2.0, 3.0]}}
    assert ivec === {:vector, %{dtype: "INTEGER8", coordinates: [1, -2]}}
    assert fvec === {:vector, %{dtype: "FLOAT32", coordinates: [1.5, 0.0]}}
    assert nonfinite == [{:float, :nan}, {:float, :infinity}, {:float, :negative_infinity}]
  end

  test "engine deadline cancels a query and the owner remains usable" do
    db = start_supervised!({Relatex, statement_timeout: 100})

    assert {:error,
            %Error{code: "Neo.ClientError.Transaction.TransactionTimedOutClientConfiguration"}} =
             Relatex.query(db, "UNWIND range(1, 2000000000) AS x RETURN count(x)")

    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(db, "RETURN 1")
  end

  test "a statement failure or malformed tail rolls back a batch" do
    db = start_supervised!(Relatex)

    for failing <- [{"RETURN 1 / 0", %{}}, :invalid] do
      assert {:error, %Error{}} =
               Relatex.transaction(db, [{"CREATE (:Undone)", %{}}, failing])

      assert {:ok, %Result{rows: [[0]]}} =
               Relatex.query(db, "MATCH (n:Undone) RETURN count(n)")
    end

    assert {:ok, [%Result{rows: [[1]]}], nil} = Relatex.transaction(db, [{"RETURN 1", %{}}])
  end

  test "competing callers see whole transactions and receive distinct write bookmarks" do
    db = start_supervised!(Relatex)

    replies =
      1..12
      |> Task.async_stream(
        fn _ ->
          Relatex.transaction(db, [
            {"CREATE (:Step)", %{}},
            {"MATCH (s:Step) RETURN count(s)", %{}}
          ])
        end,
        max_concurrency: 6
      )
      |> Enum.map(fn {:ok, {:ok, [%Result{}, %Result{rows: [[count]]}], "relate:" <> seq}} ->
        {count, seq}
      end)

    assert Enum.sort(Enum.map(replies, &elem(&1, 0))) == Enum.to_list(1..12)
    assert length(Enum.uniq_by(replies, &elem(&1, 1))) == 12
  end

  @tag :tmp_dir
  test "a capacity refusal at commit preserves the owner and earlier data", %{tmp_dir: tmp} do
    # Relate reads the native process environment at open. Give this one VM
    # a small budget without changing the configuration of other tests.
    check = """
    [path] = System.argv()
    {:ok, db} = Relatex.start_link(database: path)
    {:ok, _} = Relatex.query(db, "CREATE (:Kept)")
    {:error, %Relatex.Error{code: "Neo.ClientError.General.TransactionOutOfMemoryError"}} =
      Relatex.transaction(db, [{"UNWIND range(1, 1000) AS i CREATE (:Refused {value: i})", %{}}])
    {:ok, %{rows: [[1]]}} = Relatex.query(db, "MATCH (n:Kept) RETURN count(n)")
    {:ok, %{rows: [[0]]}} = Relatex.query(db, "MATCH (n:Refused) RETURN count(n)")
    {:ok, [_], "relate:" <> _} = Relatex.transaction(db, [{"CREATE (:Later)", %{}}])
    :ok = Relatex.stop(db)
    """

    {output, status} =
      System.cmd("elixir", ["-pa", Application.app_dir(:relatex, "ebin"), "-e", check, tmp],
        env: [{"RELATE_LOGICAL_GRAPH_SIZE_LIMIT", "131072"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end
end
