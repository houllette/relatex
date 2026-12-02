defmodule Relatex.InteractiveTransactionTest do
  use ExUnit.Case, async: true

  alias Relatex.{Error, Result}

  defmodule ReboundName do
    # Reproduce a registry rebinding between guard and dispatch. Its first
    # lookup selects the other connection, the next would select this lease.
    def whereis_name({first, rebound}) do
      if Process.put({__MODULE__, first}, :resolved), do: rebound, else: first
    end
  end

  @create "CREATE (:Scoped {n: $n})"
  @read "MATCH (n:Scoped) RETURN n.n ORDER BY n.n"

  test "a callback can use a read result in a write and choose a return value" do
    db = start_supervised!(Relatex)
    caller = self()

    assert {:ok, {:written, 42}, "relate:" <> _} =
             Relatex.transaction(db, fn tx ->
               assert self() == caller
               assert {:ok, %Result{rows: [[41]], bookmark: nil}} = Relatex.query(tx, "RETURN 41")
               {:ok, %{rows: [[n]]}} = Relatex.query(tx, "RETURN 41 + 1")
               assert {:ok, %{bookmark: nil}} = Relatex.query(tx, @create, %{"n" => n})
               {:written, n}
             end)

    assert {:ok, %{rows: [[42]]}} = Relatex.query(db, @read)
    assert {:ok, :read_only, nil} = Relatex.with_transaction(db, fn _tx -> :read_only end)
  end

  test "explicit rollback is final even when its control throw is caught inside the callback" do
    db = start_supervised!(Relatex)

    for catch_it <- [false, true] do
      assert {:error, {:discard, 123}} =
               Relatex.transaction(db, fn tx ->
                 {:ok, _} = Relatex.query(tx, @create, %{"n" => 1})

                 if catch_it do
                   catch_throw(Relatex.rollback(tx, {:discard, 123}))
                   assert {:error, %Error{}} = Relatex.query(tx, "RETURN 1")
                   :attempt_to_commit
                 else
                   Relatex.rollback(tx, {:discard, 123})
                 end
               end)
    end

    assert {:ok, %{rows: []}} = Relatex.query(db, @read)
  end

  test "ignoring a statement, parameter or result decoding error rolls back and returns its first error" do
    db = start_supervised!(Relatex)
    nested = Enum.reduce(1..64, 1, fn _, value -> [value] end)

    for {cypher, params, expected_stage} <- [
          {"BAD CYPHER", %{}, "compile"},
          {"RETURN $n", %{"n" => :unsupported}, "binding"},
          {"RETURN [$n]", %{"n" => nested}, "decode"}
        ] do
      assert {:error, %Error{} = original} =
               Relatex.transaction(db, fn tx ->
                 {:ok, _} = Relatex.query(tx, @create, %{"n" => 5})
                 {:error, original} = Relatex.query(tx, cypher, params)
                 assert {:error, ^original} = Relatex.query(tx, "RETURN 1")
                 send(self(), {:original, original})
                 :attempt_to_commit
               end)

      assert original.stage == expected_stage
      assert_received {:original, ^original}
      assert {:ok, %{rows: []}} = Relatex.query(db, @read)
    end
  end

  test "exception, throw, and exit roll back and preserve the caller's control flow" do
    db = start_supervised!(Relatex)

    for {kind, failure} <- [
          {:error, fn -> raise ArgumentError, "boom" end},
          {:throw, fn -> throw(:boom) end},
          {:exit, fn -> exit(:boom) end}
        ] do
      run = fn ->
        Relatex.transaction(db, fn tx ->
          {:ok, _} = Relatex.query(tx, @create, %{"n" => 1})
          failure.()
        end)
      end

      case kind do
        :error -> assert_raise ArgumentError, "boom", run
        :throw -> assert catch_throw(run.()) == :boom
        :exit -> assert catch_exit(run.()) == :boom
      end

      assert {:ok, %{rows: []}} = Relatex.query(db, @read)
    end
  end

  test "escaped handles, foreign processes and nested use of the same owner are refused" do
    name = __MODULE__.Named
    db = start_supervised!({Relatex, name: name})

    assert {:ok, expired, nil} =
             Relatex.transaction(name, fn tx ->
               assert {:error, %Error{stage: "binding"}} =
                        Task.await(Task.async(fn -> Relatex.query(tx, "RETURN 1") end))

               for operation <- [
                     fn -> Relatex.query(db, "RETURN 0") end,
                     fn -> Relatex.transaction(name, []) end,
                     fn -> Relatex.transaction(db, fn _ -> :nested end) end,
                     fn -> Relatex.transaction(tx, fn _ -> :nested end) end,
                     fn -> Relatex.stop(name) end,
                     fn -> Relatex.admission_stats(db) end,
                     fn -> Relatex.connect(db) end,
                     fn -> Relatex.set_namespace(db, "system") end
                   ] do
                 assert {:error, %Error{stage: "binding"}} = operation.()
               end

               assert {:ok, %{rows: [[1]]}} = Relatex.query(tx, "RETURN 1")
               tx
             end)

    assert {:error, %Error{stage: "binding"}} = Relatex.query(expired, "RETURN 1")
    assert {:error, %Error{stage: "binding"}} = Relatex.rollback(expired, :late)
    assert {:ok, %{rows: [[42]]}} = Relatex.query(db, "RETURN 42")
  end

  test "a name resolved for a callback's reentry check stays pinned through dispatch" do
    db = start_supervised!(Relatex)
    {:ok, other} = Relatex.connect(db)
    name = {:via, ReboundName, {other, db}}

    assert {:ok, %{rows: [[7]]}, nil} =
             Relatex.transaction(db, fn _tx ->
               assert {:ok, result} = Relatex.query(name, "RETURN 7")
               result
             end)
  end

  test "a bounded checkout holds one slot and releases it after caller death" do
    db = start_supervised!({Relatex, max_in_flight: 1})
    parent = self()

    {caller, monitor} =
      spawn_monitor(fn ->
        Relatex.with_transaction(db, fn tx ->
          {:ok, _} = Relatex.query(tx, @create, %{"n" => 1})
          send(parent, :written)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :written, 5_000
    assert {:ok, %{in_flight: 1}} = Relatex.admission_stats(db)
    assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.transaction(db, fn _ -> :no end)
    assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.query(db, @read)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}, 5_000
    wait_for_slots(db, 0)
    assert {:ok, %{rows: []}} = Relatex.query(db, @read)
  end

  test "waiting operations resume in order and explicit stop revokes idle and queued checkouts" do
    db = start_supervised!({Relatex, max_in_flight: 3})
    parent = self()

    holding =
      Task.async(fn ->
        Relatex.transaction(db, fn tx ->
          {:ok, _} = Relatex.query(tx, @create, %{"n" => 1})
          send(parent, :holding)

          receive do
            :continue -> :done
          end
        end)
      end)

    assert_receive :holding, 5_000
    read = Task.async(fn -> Relatex.query(db, @read) end)
    wait_for_slots(db, 2)
    another = Task.async(fn -> Relatex.transaction(db, fn _ -> :unexpected end) end)
    wait_for_slots(db, 3)
    assert :ok = Relatex.stop(db)
    assert {:ok, %{rows: []}} = Task.await(read)
    assert {:error, %Error{stage: "binding"}} = Task.await(another)
    send(holding.pid, :continue)
    assert {:error, %Error{stage: "binding"}} = Task.await(holding)
  end

  @tag :tmp_dir
  test "root supervisor shutdown drains ordinary work deferred behind an unbounded session checkout",
       %{tmp_dir: tmp} do
    path = Path.join(tmp, "graph")
    db = start_supervised!({Relatex, database: path})
    {:ok, session} = Relatex.connect(db)
    parent = self()

    holding =
      Task.async(fn ->
        Relatex.transaction(session, fn tx ->
          {:ok, _} = Relatex.query(tx, @create, %{"n" => 1})
          send(parent, :holding)

          receive do
            :continue -> :done
          end
        end)
      end)

    assert_receive :holding, 5_000

    # Synchronous system inspections ensure the queue is populated before
    # stopping the database triggers supervisor shutdown of its session.
    :erlang.trace(session, true, [:receive])
    accepted = Task.async(fn -> Relatex.query(session, @create, %{"n" => 2}) end)
    assert_receive {:trace, ^session, :receive, {:"$gen_call", _, {:query, _, _}}}, 5_000
    queued = Task.async(fn -> Relatex.transaction(session, fn _ -> :unexpected end) end)
    assert_receive {:trace, ^session, :receive, {:"$gen_call", _, :checkout}}, 5_000
    assert :queue.len(:sys.get_state(session).scope_queue) == 2

    :ok = Relatex.stop(db)
    assert {:ok, %{bookmark: "relate:" <> _}} = Task.await(accepted)
    assert {:error, %Error{stage: "binding"}} = Task.await(queued)
    send(holding.pid, :continue)
    assert {:error, %Error{stage: "binding"}} = Task.await(holding)

    {:ok, reader} = Relatex.start_link(database: path, read_only: true)
    assert {:ok, %{rows: [[2]]}} = Relatex.query(reader, @read)
    :ok = Relatex.stop(reader)
  end

  defp wait_for_slots(db, count) do
    deadline = System.monotonic_time(:millisecond) + 3_000
    wait_for_slots(db, count, deadline)
  end

  defp wait_for_slots(db, count, deadline) do
    case Relatex.admission_stats(db) do
      {:ok, %{in_flight: ^count}} ->
        :ok

      other ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: flunk("expected #{count} slots, got #{inspect(other)}")

        Process.sleep(1)
        wait_for_slots(db, count, deadline)
    end
  end
end
