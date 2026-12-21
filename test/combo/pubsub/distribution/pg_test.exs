defmodule Combo.PubSub.Distribution.PGTest do
  use ExUnit.Case, async: true

  alias Combo.PubSub
  alias Combo.PubSub.Distribution.PG

  for size <- [1, 8] do
    test "pool_size #{size} starts the configured groups and delivers direct broadcasts", %{
      test: pubsub
    } do
      size = unquote(size)
      start_supervised!({PubSub, name: pubsub, distribution: {PG, pool_size: size}})
      distribution_name = Module.concat(pubsub, "Distribution")
      assert tuple_size(:persistent_term.get(distribution_name)) == size

      :ok = PubSub.subscribe(pubsub, "topic")
      :ok = PubSub.direct_broadcast(pubsub, node(), "topic", :ping)
      assert_receive :ping
    end
  end

  test "rejects unknown options" do
    assert_raise ArgumentError, ~r/pool_sizes/, fn ->
      PG.start_link(name: __MODULE__, pubsub: PubSub, pool_sizes: 2)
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

  test "restarts workers so they rejoin after the instance PG scope crashes", %{test: pubsub} do
    start_supervised!({PubSub, name: pubsub, distribution: {PG, pool_size: 2}})

    distribution_name = Module.concat(pubsub, "Distribution")
    group = distribution_name |> :persistent_term.get() |> elem(0)
    worker_name = Module.concat(group, "Worker")
    scope = Process.whereis(distribution_name)
    worker = Process.whereis(worker_name)

    scope_ref = Process.monitor(scope)
    worker_ref = Process.monitor(worker)
    Process.exit(scope, :kill)

    assert_receive {:DOWN, ^scope_ref, :process, ^scope, :killed}
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :shutdown}

    assert_eventually(fn ->
      new_scope = Process.whereis(distribution_name)
      new_worker = Process.whereis(worker_name)

      is_pid(new_scope) and new_scope != scope and
        is_pid(new_worker) and new_worker != worker and
        new_worker in :pg.get_members(distribution_name, group)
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
