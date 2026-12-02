defmodule Relatex.SessionConflictTest do
  use ExUnit.Case, async: true

  @tag :tmp_dir
  test "database shutdown releases a paused session transaction before durable reopen", %{
    tmp_dir: path
  } do
    {:ok, db} = Relatex.start_link(database: path, max_in_flight: 2)
    {:ok, session} = Relatex.connect(db, max_in_flight: 2)
    test_pid = self()

    {caller, monitor} =
      spawn_monitor(fn ->
        Relatex.transaction(session, fn tx ->
          {:ok, _} = Relatex.query(tx, "CREATE (:Pending)")
          send(test_pid, {:paused, self()})

          receive do
            :finish -> :done
          end
        end)
      end)

    try do
      assert_receive {:paused, ^caller}, 5_000
      assert :ok = Task.async(fn -> Relatex.stop(db) end) |> Task.await(5_000)
      refute Process.alive?(session)
      {:ok, replacement} = Relatex.start_link(database: path)

      assert {:ok, %{rows: [[0]]}} =
               Relatex.query(replacement, "MATCH (n:Pending) RETURN count(n)")

      :ok = Relatex.stop(replacement)
    after
      send(caller, :finish)
      assert_receive {:DOWN, ^monitor, :process, ^caller, _}, 5_000
    end
  end

  test "overlapping transactions preserve Relate's commit conflict and release both connections" do
    db = start_supervised!(Relatex)

    assert {:ok, _} =
             Relatex.query(db, "CREATE CONSTRAINT u_id FOR (u:User) REQUIRE u.id IS UNIQUE")

    {:ok, first} = Relatex.connect(db)
    {:ok, second} = Relatex.connect(db, max_in_flight: 1)
    test_pid = self()

    contenders =
      for session <- [first, second] do
        task =
          Task.async(fn ->
            Relatex.transaction(session, fn tx ->
              {:ok, _} = Relatex.query(tx, "CREATE (:User {id: 7})")
              send(test_pid, {:staged, self()})

              receive do
                :commit -> :inserted
              after
                5_000 -> raise "test did not release the transaction"
              end
            end)
          end)

        pid = task.pid
        assert_receive {:staged, ^pid}, 5_000
        task
      end

    [winner, loser] = contenders
    send(winner.pid, :commit)
    assert {:ok, :inserted, "relate:" <> _} = Task.await(winner)
    send(loser.pid, :commit)

    assert {:error,
            %Relatex.Error{code: "Neo.TransientError.Transaction.Outdated", retryable: true}} =
             Task.await(loser)

    for session <- [first, second, db] do
      assert {:ok, %{rows: [[1]]}} = Relatex.query(session, "MATCH (u:User) RETURN count(u)")
    end
  end
end
