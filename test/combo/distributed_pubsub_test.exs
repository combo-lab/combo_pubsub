defmodule Combo.PubSub.DistributedTest do
  use Combo.PubSub.NodeCase

  alias Combo.PubSub
  alias Combo.PubSub.RemoteDelivery

  @node1 :"node1@127.0.0.1"
  @node2 :"node2@127.0.0.1"
  @node3 :"node3@127.0.0.1"
  @node4 :"node4@127.0.0.1"

  setup config do
    {:ok, %{pubsub: Combo.PubSubTest, topic: Atom.to_string(config.test)}}
  end

  test "broadcast targets all nodes", config do
    PubSub.subscribe(config.pubsub, config.topic)
    spy_on_pubsub(@node1, config.pubsub, self(), config.topic)
    spy_on_pubsub(@node2, config.pubsub, self(), config.topic)

    :ok = PubSub.broadcast(config.pubsub, config.topic, :ping)
    assert_receive :ping
    assert_receive {@node1, :ping}
    assert_receive {@node2, :ping}

    :ok = PubSub.broadcast!(config.pubsub, config.topic, :ping)
    assert_receive :ping
    assert_receive {@node1, :ping}
    assert_receive {@node2, :ping}
  end

  test "broadcast recovers after a remote PubSub PG scope crashes", config do
    spy_on_pubsub(@node1, config.pubsub, self(), config.topic)

    distribution_name = Module.concat(config.pubsub, "Distribution")
    groups = :pg.which_local_groups(distribution_name)
    assert groups != []

    old_workers =
      for group <- groups do
        [worker] = :rpc.call(@node1, :pg, :get_local_members, [distribution_name, group])
        worker
      end

    scope = :rpc.block_call(@node1, Process, :whereis, [distribution_name])

    true = :rpc.block_call(@node1, Process, :exit, [scope, :kill])

    assert_eventually(fn ->
      new_scope = :rpc.block_call(@node1, Process, :whereis, [distribution_name])

      is_pid(new_scope) and new_scope != scope and
        Enum.all?(groups, fn group ->
          Enum.any?(:pg.get_members(distribution_name, group), fn pid ->
            node(pid) == @node1 and pid not in old_workers
          end)
        end)
    end)

    :ok = PubSub.broadcast(config.pubsub, config.topic, :ping)
    assert_receive {@node1, :ping}
  end

  test "local_broadcast targets only the current node", config do
    PubSub.subscribe(config.pubsub, config.topic)
    spy_on_pubsub(@node1, config.pubsub, self(), config.topic)
    spy_on_pubsub(@node2, config.pubsub, self(), config.topic)

    :ok = PubSub.local_broadcast(config.pubsub, config.topic, :ping)
    assert_receive :ping
    refute_receive {@node1, :ping}
    refute_receive {@node2, :ping}
  end

  test "direct_broadcast targets a specific node", config do
    spy_on_pubsub(@node1, config.pubsub, self(), config.topic)

    :ok = PubSub.direct_broadcast(config.pubsub, @node1, config.topic, :ping)
    assert_receive {@node1, :ping}
    :ok = PubSub.direct_broadcast!(config.pubsub, @node1, config.topic, :ping)
    assert_receive {@node1, :ping}

    :ok = PubSub.direct_broadcast(config.pubsub, @node2, config.topic, :ping)
    refute_receive {@node1, :ping}
    :ok = PubSub.direct_broadcast!(config.pubsub, @node2, config.topic, :ping)
    refute_receive {@node1, :ping}
  end

  test "direct_broadcast/4 uses custom delivery only on the target node", config do
    topic = config.topic
    PubSub.subscribe(config.pubsub, topic)
    spy_on_pubsub(@node2, config.pubsub, self(), topic)

    spy_on_pubsub_with_delivery(
      @node1,
      config.pubsub,
      self(),
      topic,
      {RemoteDelivery, {:custom, topic}}
    )

    :ok = PubSub.direct_broadcast(config.pubsub, @node1, topic, :ping)

    refute_receive :ping
    refute_receive {:sent, _, _, _}

    refute_receive {@node1, :ping}
    assert_receive {@node1, {:sent, @node1, {:custom, ^topic}, :ping, nil}}

    refute_receive {@node2, _}
  end

  test ":delivery is honoured for remote subscribers", config do
    topic = config.topic

    spy_on_pubsub_with_delivery(
      @node1,
      config.pubsub,
      self(),
      topic,
      {RemoteDelivery, {:custom, topic}}
    )

    :ok = PubSub.broadcast(config.pubsub, config.topic, :ping)
    assert_receive {@node1, {:sent, @node1, {:custom, ^topic}, :ping, nil}}
  end

  test "direct_broadcast!/4 uses custom delivery only on the target node", config do
    topic = config.topic
    PubSub.subscribe(config.pubsub, topic)
    spy_on_pubsub(@node2, config.pubsub, self(), topic)

    spy_on_pubsub_with_delivery(
      @node1,
      config.pubsub,
      self(),
      topic,
      {RemoteDelivery, {:custom, topic}}
    )

    :ok = PubSub.direct_broadcast!(config.pubsub, @node1, topic, :ping)

    refute_receive :ping
    refute_receive {:sent, _, _, _}

    assert_receive {@node1, {:sent, @node1, {:custom, ^topic}, :ping, nil}}
    refute_receive {@node1, _}

    refute_receive {@node2, _}
  end

  test "broadcast is received by other node that has pool_size > broadcast_pool_size", config do
    spy_on_pubsub(@node1, config.pubsub, self(), config.topic)
    # node3 has pool_size = 4, broadcast_pool_size = 1
    spy_on_pubsub(@node3, config.pubsub, self(), config.topic)

    :ok = PubSub.broadcast(config.pubsub, config.topic, :ping)
    assert_receive {@node3, :ping}
  end

  test "broadcast is received by other node that was broadcast from node that has broadcast_pool_size < pool_size",
       config do
    # node4 has pool_size = 1, message is sent from node3 that has pool_size = 4, broadcast_pool_size = 1
    spy_on_pubsub(@node1, config.pubsub, self(), config.topic)
    spy_on_pubsub(@node2, config.pubsub, self(), config.topic)
    spy_on_pubsub(@node3, config.pubsub, self(), config.topic)
    spy_on_pubsub(@node4, config.pubsub, self(), config.topic)

    broadcast_from_node(@node3, config.pubsub, config.topic, :ping)

    assert_receive {@node1, :ping}
    assert_receive {@node2, :ping}
    assert_receive {@node3, :ping}
    assert_receive {@node4, :ping}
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
