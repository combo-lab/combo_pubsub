defmodule Combo.PubSub.Distribution.PGTest do
  use ExUnit.Case, async: true

  alias Combo.PubSub
  alias Combo.PubSub.Distribution.PG

  test "ref/1 includes the distribution name and effective broadcast pool size", %{test: pubsub} do
    distribution_name = Module.concat(pubsub, "Distribution")

    assert PG.ref(pubsub: pubsub) == {distribution_name, 1}
    assert PG.ref(pubsub: pubsub, pool_size: 4) == {distribution_name, 4}
    assert PG.ref(pubsub: pubsub, pool_size: 4, broadcast_pool_size: 2) == {distribution_name, 2}
  end

  for size <- [1, 8] do
    test "pool_size #{size} starts the configured groups and delivers direct broadcasts", %{
      test: pubsub
    } do
      size = unquote(size)
      start_supervised!({PubSub, name: pubsub, distribution: {PG, pool_size: size}})
      distribution_name = Module.concat(pubsub, "Distribution")
      supervisor = Module.concat(distribution_name, "Supervisor")

      {PG.WorkerSupervisor, pool, :supervisor, _} =
        List.keyfind(Supervisor.which_children(supervisor), PG.WorkerSupervisor, 0)

      children = Supervisor.which_children(pool)

      for group <- 1..size do
        assert [pid] = PG.Scope.members(distribution_name, group)
        assert {{:worker, group}, pid, :worker, [PG.Worker]} in children
        assert Process.info(pid, :registered_name) == {:registered_name, []}
      end

      :ok = PubSub.subscribe(pubsub, "topic")
      :ok = PubSub.direct_broadcast(pubsub, node(), "topic", :ping)
      assert_receive :ping
    end
  end

  test "direct broadcasts use only the configured broadcast groups", %{test: pubsub} do
    start_supervised!(
      {PubSub, name: pubsub, distribution: {PG, pool_size: 4, broadcast_pool_size: 1}}
    )

    distribution_name = Module.concat(pubsub, "Distribution")

    for group <- 2..4 do
      [pid] = PG.Scope.members(distribution_name, group)
      :ok = :pg.leave(distribution_name, group, pid)
    end

    :ok = PubSub.subscribe(pubsub, "topic")
    :ok = PubSub.direct_broadcast(pubsub, node(), "topic", :ping)
    assert_receive :ping
  end

  test "direct broadcasts remain best-effort when the target is not a PG member", %{test: pubsub} do
    start_supervised!({PubSub, name: pubsub, distribution: PG})

    :ok = PubSub.subscribe(pubsub, "topic")
    :ok = PubSub.direct_broadcast(pubsub, :"missing@127.0.0.1", "topic", :ping)
    refute_receive :ping
  end

  test "rejects unknown options" do
    assert_raise ArgumentError, ~r/pool_sizes/, fn ->
      PG.start_link(pubsub: PubSub, pool_sizes: 2)
    end
  end

  test "requires positive integer pool sizes", %{test: pubsub} do
    for key <- [:pool_size, :broadcast_pool_size], value <- [0, -1, 1.5] do
      distribution_opts = Keyword.put([pool_size: 2], key, value)
      opts = [name: pubsub, distribution: {PG, distribution_opts}]

      assert {:error, {{:shutdown, {:failed_to_start_child, PG, message}}, _}} =
               start_supervised({PubSub, opts})

      assert message == "the #{inspect(key)} option must be a positive integer"
    end
  end

  test "pool_size can't be smaller than broadcast_pool_size", %{test: pubsub} do
    opts = [name: pubsub, distribution: {PG, pool_size: 1, broadcast_pool_size: 2}]

    assert {:error, {{:shutdown, {:failed_to_start_child, PG, message}}, _}} =
             start_supervised({PubSub, opts})

    assert message ==
             "the :pool_size option must be greater than or equal to the :broadcast_pool_size option"
  end

  defmodule ProbeDelivery do
    @behaviour PubSub.Delivery

    @impl true
    def deliver(pid, _, message, state) do
      send(pid, {:dispatch, self(), message})

      case message do
        :fail ->
          raise "delivery failed"

        :pause ->
          receive do
            :resume -> state
          after
            2_000 -> raise "delivery timed out"
          end

        :ping ->
          state
      end
    end
  end

  test "local delivery exceptions propagate to the caller", %{test: pubsub} do
    start_supervised!({PubSub, name: pubsub})
    :ok = PubSub.subscribe(pubsub, "topic", delivery: {ProbeDelivery, nil})

    assert_raise RuntimeError, "delivery failed", fn ->
      PubSub.local_broadcast(pubsub, "topic", :fail)
    end

    assert_received {:dispatch, caller, :fail}
    assert caller == self()
  end

  test "a blocked delivery delays subsequent messages on the same worker", %{test: pubsub} do
    start_supervised!({PubSub, name: pubsub})
    :ok = PubSub.subscribe(pubsub, "topic", delivery: {ProbeDelivery, nil})

    :ok = PubSub.direct_broadcast(pubsub, node(), "topic", :pause)
    assert_receive {:dispatch, worker, :pause}
    :ok = PubSub.direct_broadcast(pubsub, node(), "topic", :ping)
    refute_receive {:dispatch, _, :ping}

    send(worker, :resume)
    assert_receive {:dispatch, ^worker, :ping}
  end

  @tag capture_log: true
  test "a delivery exception crashes the PG worker but not the sender", %{test: pubsub} do
    start_supervised!({PubSub, name: pubsub})
    :ok = PubSub.subscribe(pubsub, "topic", delivery: {ProbeDelivery, nil})
    distribution_name = Module.concat(pubsub, "Distribution")
    [worker] = PG.Scope.members(distribution_name, 1)
    ref = Process.monitor(worker)

    :ok = PubSub.direct_broadcast(pubsub, node(), "topic", :fail)
    assert_receive {:dispatch, ^worker, :fail}

    assert_receive {:DOWN, ^ref, :process, ^worker,
                    {%RuntimeError{message: "delivery failed"}, _}}

    assert_eventually(fn ->
      match?([pid] when pid != worker, PG.Scope.members(distribution_name, 1))
    end)

    :ok = PubSub.direct_broadcast(pubsub, node(), "topic", :ping)
    assert_receive {:dispatch, replacement, :ping}
    assert replacement != worker
  end

  test "a failed worker rejoins without restarting its scope or siblings", %{test: pubsub} do
    start_supervised!({PubSub, name: pubsub, distribution: {PG, pool_size: 2}})
    distribution_name = Module.concat(pubsub, "Distribution")
    scope_pid = Process.whereis(distribution_name)
    [worker] = PG.Scope.members(distribution_name, 1)
    [sibling] = PG.Scope.members(distribution_name, 2)

    Process.exit(worker, :kill)

    assert_eventually(fn ->
      match?([pid] when pid != worker, PG.Scope.members(distribution_name, 1))
    end)

    assert Process.whereis(distribution_name) == scope_pid
    assert PG.Scope.members(distribution_name, 2) == [sibling]
    assert Process.alive?(sibling)
  end

  test "restarts workers so they rejoin after the instance PG scope crashes", %{test: pubsub} do
    start_supervised!({PubSub, name: pubsub, distribution: {PG, pool_size: 2}})

    distribution_name = Module.concat(pubsub, "Distribution")
    scope = Process.whereis(distribution_name)
    workers = for group <- 1..2, do: {group, PG.Scope.members(distribution_name, group)}
    scope_ref = Process.monitor(scope)
    Process.exit(scope, :kill)

    assert_receive {:DOWN, ^scope_ref, :process, ^scope, :killed}

    assert_eventually(fn ->
      new_scope = Process.whereis(distribution_name)

      is_pid(new_scope) and new_scope != scope and
        Enum.all?(workers, fn {group, [worker]} ->
          not Process.alive?(worker) and
            match?([pid] when pid != worker, PG.Scope.members(distribution_name, group))
        end)
    end)
  end

  defp assert_eventually(fun, attempts \\ 100)

  defp assert_eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      :ok
    else
      Process.sleep(10)
      assert_eventually(fun, attempts - 1)
    end
  end

  defp assert_eventually(_fun, 0), do: flunk("condition did not become true")
end
