defmodule Relatex.MetadataTest do
  use ExUnit.Case, async: true

  alias Relatex.Result

  test "auto-commit results own their counters, timings and write bookmark" do
    {:ok, db} = Relatex.start_link()
    {:ok, created} = Relatex.query(db, "CREATE (:First {id: 1})-[:NEXT]->(:Second)")
    {:ok, read} = Relatex.query(db, "MATCH (n:First) RETURN n.id")
    {:ok, empty_write} = Relatex.query(db, "MATCH (n:Absent) SET n.id = 2")
    :ok = Relatex.stop(db)

    assert "relate:" <> _sequence = created.bookmark

    assert %{"nodes_created" => 2, "relationships_created" => 1, "properties_set" => 1} =
             created.stats

    assert %Result{rows: [[1]], notifications: [], bookmark: nil, plan: nil} = read

    counters =
      ~w(nodes_created nodes_deleted relationships_created relationships_deleted properties_set labels_added labels_removed indexes_added indexes_removed constraints_added constraints_removed)

    assert read.stats == Map.new(counters, &{&1, 0})
    assert empty_write.bookmark == nil

    for result <- [created, read, empty_write] do
      phases = [result.parse_ms, result.plan_ms, result.execute_ms]
      assert Enum.all?([result.elapsed_ms | phases], &(is_float(&1) and &1 >= 0.0))
      assert Enum.sum(phases) <= result.elapsed_ms + 1.0e-9
    end
  end

  test "the batch commit supplies its bookmark and each statement retains its own counters" do
    {:ok, db} = Relatex.start_link()

    assert {:ok, [created, read], "relate:" <> _sequence} =
             Relatex.transaction(db, [
               {"CREATE (:Item)", %{}},
               {"MATCH (i:Item) RETURN count(i)", %{}}
             ])

    assert created.stats["nodes_created"] == 1
    assert read.stats["nodes_created"] == 0
    assert created.bookmark == nil and read.bookmark == nil
    assert read.rows == [[1]]
    :ok = Relatex.stop(db)
  end

  test "EXPLAIN and PROFILE preserve the engine's structured plans and notifications" do
    {:ok, db} = Relatex.start_link()

    for {verb, profiled} <- [{"EXPLAIN", false}, {"PROFILE", true}] do
      {:ok, result} = Relatex.query(db, "#{verb} MATCH (a), (b) RETURN a, b")

      assert %{
               "schema" => "relate.plan/v1",
               "profiled" => ^profiled,
               "root" => %{"operator" => _}
             } = result.plan

      assert Enum.any?(
               result.notifications,
               &match?(
                 %{
                   "code" => "Neo.ClientNotification.Statement.CartesianProduct",
                   "remedy" => remedy
                 }
                 when is_binary(remedy),
                 &1
               )
             )

      assert result.bookmark == nil
    end

    :ok = Relatex.stop(db)
  end

  test "a malformed native summary produces a decode error" do
    summary = %{stats: "{}", notifications: "[]", plan: nil}

    for {key, invalid} <- [stats: "[]", notifications: "{}", plan: "null", plan: "{"] do
      assert {:error, %Relatex.Error{code: "Relatex.DecodeError", retryable: false}} =
               Result.from_native(Map.put(summary, key, invalid))
    end
  end
end
