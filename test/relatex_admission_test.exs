defmodule Relatex.AdmissionTest do
  use ExUnit.Case, async: true

  alias Relatex.{Error, Result}

  test "a suspended executor holds the only slot and refuses fresh reads and writes" do
    db = start_supervised!({Relatex, max_in_flight: 1, name: __MODULE__.Busy})
    executor = :sys.get_state(db).executor
    :sys.suspend(executor)

    try do
      running =
        submitted(db, fn ->
          Relatex.transaction(__MODULE__.Busy, [{"CREATE (:Accepted)", %{}}])
        end)

      outcomes =
        1..24
        |> Task.async_stream(
          fn
            n when rem(n, 5) == 0 ->
              Relatex.query(db, "RETURN 1")

            n when rem(n, 5) == 1 ->
              Relatex.query(__MODULE__.Busy, "CREATE (:Rejected)")

            n when rem(n, 5) == 2 ->
              GenServer.call(db, {:query, "CREATE (:Rejected)", %{}})

            n when rem(n, 5) == 3 ->
              GenServer.call(db, {:transaction, [{"CREATE (:Rejected)", %{}}]})

            _n ->
              Relatex.transaction(db, [{"CREATE (:Rejected)", %{}}])
          end,
          max_concurrency: 8
        )
        |> Enum.map(fn {:ok, outcome} -> outcome end)

      Enum.each(outcomes, fn outcome ->
        assert {:error, %Error{code: "Relatex.Overloaded", stage: "admission", retryable: true}} =
                 outcome
      end)

      assert {:ok, %{max_in_flight: 1, in_flight: 1, rejected: 24}} =
               Relatex.admission_stats(__MODULE__.Busy)

      :sys.resume(executor)
      assert {:ok, [%Result{}], "relate:" <> _} = Task.await(running)
    after
      :sys.resume(executor)
    end

    assert {:ok, %{max_in_flight: 1, in_flight: 0, rejected: 24}} = Relatex.admission_stats(db)
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(db, "MATCH (n:Accepted) RETURN count(n)")
    assert {:ok, %Result{rows: [[0]]}} = Relatex.query(db, "MATCH (n:Rejected) RETURN count(n)")
  end

  test "capacity includes waiting transactions and each submitted batch runs in order" do
    db = start_supervised!({Relatex, max_in_flight: 2})
    executor = :sys.get_state(db).executor
    :sys.suspend(executor)

    try do
      write = submitted(db, fn -> Relatex.query(db, "CREATE (:First)") end)

      read_then_write =
        submitted(db, fn ->
          Relatex.transaction(db, [
            {"MATCH (n:First) RETURN count(n)", %{}},
            {"CREATE (:Second)", %{}}
          ])
        end)

      assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.query(db, "CREATE (:Lost)")
      :sys.resume(executor)
      assert {:ok, %Result{}} = Task.await(write)

      assert {:ok, [%Result{rows: [[1]]}, %Result{}], "relate:" <> _} =
               Task.await(read_then_write)
    after
      :sys.resume(executor)
    end

    assert {:ok, %Result{rows: [[2]]}} = Relatex.query(db, "MATCH (n) RETURN count(n)")
  end

  test "losing a caller between reservation and submission releases its slot" do
    db = start_supervised!({Relatex, max_in_flight: 1})
    parent = self()

    # Split the public call's handshake to reproduce the caller exiting before sending its payload.
    {caller, ref} =
      spawn_monitor(fn ->
        {:ok, ^db, _ticket} = GenServer.call(db, :admit)
        send(parent, :reserved)

        receive do
          :exit -> :ok
        end
      end)

    assert_receive :reserved, 5_000
    assert {:ok, %{max_in_flight: 1, in_flight: 1, rejected: 0}} = Relatex.admission_stats(db)
    assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.query(db, "RETURN 1")
    :erlang.trace(db, true, [:receive])
    send(caller, :exit)
    assert_receive {:DOWN, ^ref, :process, ^caller, :normal}, 5_000
    assert_receive {:trace, ^db, :receive, {:DOWN, _, :process, ^caller, :normal}}, 5_000
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(db, "RETURN 1")
  end

  @tag :tmp_dir
  test "the owner drains accepted work when its caller exits and stop races execution", %{
    tmp_dir: root
  } do
    db = start_supervised!({Relatex, database: root, max_in_flight: 1})
    executor = :sys.get_state(db).executor
    :sys.suspend(executor)

    try do
      write = submitted(db, fn -> Relatex.query(db, "CREATE (:Durable)") end)
      Process.unlink(write.pid)
      Process.exit(write.pid, :kill)
      assert Task.yield(write, 5_000) == {:exit, :killed}
      assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.query(db, "RETURN 1")
      :erlang.trace(db, true, [:receive])
      stop = Task.async(fn -> Relatex.stop(db) end)
      stop_pid = stop.pid
      assert_receive {:trace, ^db, :receive, {:"$gen_call", {^stop_pid, _}, :stop}}, 5_000

      assert {:error, %Error{stage: "binding", message: "Relatex owner is closing"}} =
               Relatex.admission_stats(db)

      :sys.resume(executor)
      assert :ok = Task.await(stop)
    after
      if Process.alive?(executor), do: :sys.resume(executor)
    end

    reopened = start_supervised!({Relatex, database: root}, id: :reopened)

    assert {:ok, %Result{rows: [[1]]}} =
             Relatex.query(reopened, "MATCH (n:Durable) RETURN count(n)")
  end

  @tag :tmp_dir
  test "normal OTP shutdown delivers accepted replies and waits for the durable store to close",
       %{
         tmp_dir: root
       } do
    db = start_supervised!({Relatex, database: root, max_in_flight: 1})
    executor = :sys.get_state(db).executor
    :sys.suspend(executor)

    {write, stop} =
      try do
        write = submitted(db, fn -> Relatex.query(db, "CREATE (:Committed) RETURN 7") end)
        :erlang.trace(db, true, [:send])
        stop = Task.async(fn -> GenServer.stop(db, :normal) end)

        # Shutdown is draining the suspended executor. It must stay alive to forward the reply.
        assert_receive {:trace, ^db, :send, {:"$gen_call", _, :stop}, ^executor}, 5_000
        assert Process.alive?(db)
        {write, stop}
      after
        :sys.resume(executor)
      end

    assert {:ok, %Result{rows: [[7]]}} = Task.await(write)
    assert :ok = Task.await(stop)
    refute Process.alive?(executor)
    reopened = start_supervised!({Relatex, database: root}, id: :reopened)

    assert {:ok, %Result{rows: [[1]]}} =
             Relatex.query(reopened, "MATCH (n:Committed) RETURN count(n)")
  end

  test "an engine failure or invalid statement batch leaves capacity for the next caller" do
    db = start_supervised!({Relatex, max_in_flight: 1})

    assert {:error, %Error{stage: "runtime"}} = Relatex.query(db, "RETURN 1 / 0")

    assert {:error, %Error{stage: "binding"}} =
             Relatex.transaction(db, [{"CREATE (:Lost)", %{}}, :bad])

    assert {:ok, %Result{rows: [[0]]}} = Relatex.query(db, "MATCH (n:Lost) RETURN count(n)")
  end

  @tag :tmp_dir
  @tag capture_log: true
  test "a failed executor restarts the registered owner with its data and a fresh capacity slot",
       %{
         tmp_dir: root
       } do
    registry = __MODULE__.Owners
    start_supervised!({Registry, name: registry, keys: :unique})
    name = {:via, Registry, {registry, "agent"}}
    db = start_supervised!({Relatex, database: root, max_in_flight: 1, name: name})
    assert {:ok, %Result{}} = Relatex.query(name, "CREATE (:Kept)")
    assert {:ok, ^db, _ticket} = GenServer.call(name, :admit)

    assert {:error, %Error{code: "Relatex.Overloaded"}} = Relatex.query(name, "RETURN 1")
    assert {:ok, %{rejected: 1}} = Relatex.admission_stats(name)

    {:parent, supervisor} = Process.info(db, :parent)
    :erlang.trace(supervisor, true, [:procs])
    ref = Process.monitor(db)
    Process.exit(:sys.get_state(db).executor, :kill)
    assert_receive {:DOWN, ^ref, :process, ^db, reason}, 5_000
    refute reason in [:normal, :shutdown]
    assert_receive {:trace, ^supervisor, :spawn, replacement, _entrypoint}, 5_000

    assert {:ok, %Result{rows: [[1]]}} =
             Relatex.query(replacement, "MATCH (n:Kept) RETURN count(n)")

    assert {:ok, %{max_in_flight: 1, in_flight: 0, rejected: 0}} = Relatex.admission_stats(name)
    assert GenServer.whereis(name) == replacement
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(name, "RETURN 1")
  end

  @tag :tmp_dir
  test "one caller follows a re-registered name across admission modes and normal shutdown", %{
    tmp_dir: root
  } do
    name = __MODULE__.ReusedName
    opts = [name: name, database: root]
    first = start_supervised!({Relatex, opts}, id: :first_unbounded)
    # This caller has now used the unbounded fast path for this name.
    assert {:ok, %Result{}} = Relatex.query(name, "CREATE (:Prior)")
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(name, "RETURN 1")
    assert :ok = GenServer.stop(first)

    bounded = start_supervised!({Relatex, Keyword.put(opts, :max_in_flight, 1)}, id: :bounded)
    executor = :sys.get_state(bounded).executor
    ref = Process.monitor(executor)
    assert {:ok, ^bounded, _ticket} = GenServer.call(name, :admit)

    assert {:error, %Error{code: "Relatex.Overloaded"}} =
             Relatex.query(name, "CREATE (:Unexpected)")

    assert :ok = GenServer.stop(bounded, :normal)
    assert_receive {:DOWN, ^ref, :process, ^executor, _reason}, 5_000

    last = start_supervised!({Relatex, opts}, id: :last_unbounded)
    assert GenServer.whereis(name) == last
    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(name, "MATCH (n) RETURN count(n)")
    assert :ok = Relatex.stop(name)
    refute Process.alive?(last)
    final = start_supervised!({Relatex, opts}, id: :immediate_reopen)
    assert GenServer.whereis(name) == final
  end

  test "the maximum must be a positive integer or infinity" do
    for value <- [0, -1, 1.5, nil] do
      assert_raise ArgumentError, fn -> Relatex.start_link(max_in_flight: value) end
    end

    db = start_supervised!({Relatex, max_in_flight: :infinity})

    assert Relatex.admission_stats(db) ==
             {:ok, %{max_in_flight: :infinity, in_flight: :untracked, rejected: 0}}

    assert {:ok, %Result{rows: [[1]]}} = Relatex.query(db, "RETURN 1")
  end

  test "mixed readers and writers observe only whole transaction boundaries" do
    db = start_supervised!({Relatex, max_in_flight: 16})

    outcomes =
      1..48
      |> Task.async_stream(
        fn n ->
          if rem(n, 2) == 0 do
            Relatex.transaction(db, [{"CREATE (:Item)", %{}}, {"CREATE (:Item)", %{}}])
          else
            Relatex.query(db, "MATCH (i:Item) RETURN count(i)")
          end
        end,
        max_concurrency: 12
      )
      |> Enum.map(fn {:ok, outcome} -> outcome end)

    {writes, reads} = Enum.split_with(outcomes, &match?({:ok, [_, _], "relate:" <> _}, &1))
    assert length(writes) == 24

    Enum.each(reads, fn outcome ->
      assert {:ok, %Result{rows: [[count]]}} = outcome
      assert rem(count, 2) == 0
    end)

    assert {:ok, %Result{rows: [[48]]}} = Relatex.query(db, "MATCH (i:Item) RETURN count(i)")
  end

  # Wait for the owner to receive this caller's request before sending the next one.
  # This keeps the saturation condition stable without a long-running test query.
  defp submitted(db, fun) do
    :erlang.trace(db, true, [:receive])
    task = Task.async(fun)
    pid = task.pid
    assert_receive {:trace, ^db, :receive, {:"$gen_call", {^pid, _ref}, {:submit, _, _}}}, 5_000
    :erlang.trace(db, false, [:receive])
    task
  end
end
