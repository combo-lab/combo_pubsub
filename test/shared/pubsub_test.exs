defmodule Combo.PubSubTest do
  @moduledoc """
  Sets up PubSub Adapter testcases.

  ## Usage

  To test a PubSub adapter, set the `:test_adapter` on the `:combo_pubsub`
  configuration and require this file, ie:

      # your_pubsub_adapter_test.exs
      Application.put_env(:combo_pubsub, :test_adapter, {Combo.PubSub.Adapters.PG, []})
      Code.require_file "../deps/combo_pubsub/test/shared/pubsub_test.exs", __DIR__

  """

  use ExUnit.Case, async: true
  alias Combo.PubSub

  defp subscribers(config, topic) do
    Registry.lookup(config.pubsub, topic)
  end

  defp rpc(pid, func) do
    Agent.get(pid, fn :ok -> func.() end)
  end

  defp spawn_pid do
    {:ok, pid} = Agent.start_link(fn -> :ok end)
    pid
  end

  defmodule CustomSender do
    @behaviour Combo.PubSub.Sender

    @impl true
    def send(pid, metadata, message, state) do
      Kernel.send(pid, {:custom, metadata, message})
      state
    end
  end

  setup config do
    size = config[:pool_size] || 1

    registry_size =
      config[:registry_size] || config[:registry_pool_size] || config[:pool_size] || 1

    {adapter, adapter_opts} = Application.get_env(:combo_pubsub, :test_adapter)

    adapter_opts =
      [
        adapter: adapter,
        name: config.test,
        pool_size: size,
        registry: [partitions: registry_size]
      ] ++
        adapter_opts

    start_supervised!({Combo.PubSub, adapter_opts})

    opts = %{
      pubsub: config.test,
      topic: to_string(config.test),
      pool_size: size,
      node: Combo.PubSub.node_name(config.test),
      adapter_name: Module.concat(config.test, "Adapter")
    }

    {:ok, opts}
  end

  test "node_name/1 returns the node name", config do
    assert is_atom(config.node) or is_binary(config.node)
  end

  for size <- [1, 8] do
    @tag pool_size: size
    test "pool #{size}: subscribe and unsubscribe", config do
      pid = spawn_pid()
      assert subscribers(config, config.topic) |> length == 0
      assert rpc(pid, fn -> PubSub.subscribe(config.pubsub, config.topic) end)
      assert subscribers(config, config.topic) == [{pid, nil}]
      assert rpc(pid, fn -> PubSub.unsubscribe(config.pubsub, config.topic) end)
      assert subscribers(config, config.topic) |> length == 0
    end

    @tag pool_size: size
    test "pool #{size}: subscribe and unsubscribe with sender", config do
      pid = spawn_pid()
      pid2 = spawn_pid()
      assert subscribers(config, config.topic) |> length == 0

      # Subscribe with the same sender and different metadata
      assert :ok =
               rpc(pid, fn ->
                 PubSub.subscribe(config.pubsub, config.topic, sender: {CustomSender, :custom})
               end)

      assert :ok =
               rpc(pid, fn ->
                 PubSub.subscribe(config.pubsub, config.topic, sender: {CustomSender, :other})
               end)

      assert rpc(pid2, fn -> PubSub.subscribe(config.pubsub, config.topic) end)

      # Verify all subscriptions exist
      assert length(subscribers(config, config.topic)) == 3
      assert {pid, {CustomSender, :custom}} in subscribers(config, config.topic)
      assert {pid, {CustomSender, :other}} in subscribers(config, config.topic)
      assert {pid2, nil} in subscribers(config, config.topic)

      # Unsubscribe only the sender subscription with :custom metadata
      assert :ok =
               rpc(pid, fn ->
                 PubSub.unsubscribe(config.pubsub, config.topic, sender: {CustomSender, :custom})
               end)

      # Verify only :custom was removed, others remain
      assert length(subscribers(config, config.topic)) == 2
      assert {pid, {CustomSender, :other}} in subscribers(config, config.topic)
      assert {pid2, nil} in subscribers(config, config.topic)
      refute {pid, {CustomSender, :custom}} in subscribers(config, config.topic)
    end

    @tag pool_size: size
    test "pool #{size}: broadcast/3 and broadcast!/3 publishes message to each subscriber",
         config do
      PubSub.subscribe(config.pubsub, config.topic)
      :ok = PubSub.broadcast(config.pubsub, config.topic, :ping)
      assert_receive :ping
      :ok = PubSub.broadcast!(config.pubsub, config.topic, :ping)
      assert_receive :ping
    end

    @tag pool_size: size
    test "pool #{size}: broadcast/3 does not publish message to other topic subscribers",
         config do
      PubSub.subscribe(config.pubsub, "unknown")

      Enum.each(0..10, fn _ ->
        rpc(spawn_pid(), fn -> PubSub.subscribe(config.pubsub, config.topic) end)
      end)

      :ok = PubSub.broadcast(config.pubsub, config.topic, :ping)
      refute_received :ping
    end

    @tag pool_size: size
    test "pool #{size}: broadcast_from/4 and broadcast_from!/4 skips sender", config do
      PubSub.subscribe(config.pubsub, config.topic)

      PubSub.broadcast_from(config.pubsub, self(), config.topic, :ping)
      refute_received :ping

      PubSub.broadcast_from!(config.pubsub, self(), config.topic, :ping)
      refute_received :ping
    end

    @tag pool_size: size
    test "pool #{size}: unsubscribe on not subscribed topic noops", config do
      assert :ok = PubSub.unsubscribe(config.pubsub, config.topic)
      assert subscribers(config, config.topic) == []
    end

    @tag pool_size: size
    test "pool #{size}: direct_broadcast sends to given node", config do
      PubSub.subscribe(config.pubsub, config.topic)

      PubSub.direct_broadcast(config.node, config.pubsub, config.topic, :ping)
      assert_receive :ping

      PubSub.direct_broadcast!(config.node, config.pubsub, config.topic, :ping)
      assert_receive :ping
    end

    @tag pool_size: size
    test "pool #{size}: direct_broadcast sends to unknown node", config do
      PubSub.subscribe(config.pubsub, config.topic)

      PubSub.direct_broadcast(:"IDONTKNOW@127.0.0.1", config.pubsub, config.topic, :ping)
      refute_received :ping

      PubSub.direct_broadcast!(:"IDONTKNOW@127.0.0.1", config.pubsub, config.topic, :ping)
      refute_received :ping
    end

    @tag pool_size: size
    test "pool #{size}: local_broadcast sends to the current node", config do
      PubSub.subscribe(config.pubsub, config.topic)

      PubSub.local_broadcast(config.pubsub, config.topic, :ping)
      assert_receive :ping
    end

    @tag pool_size: size
    test "pool #{size}: local_broadcast_from/4 skips sender", config do
      PubSub.subscribe(config.pubsub, config.topic)

      PubSub.local_broadcast_from(config.pubsub, self(), config.topic, :ping)
      refute_received :ping
    end

    @tag pool_size: size
    test "pool #{size}: with sender", %{topic: topic, test: test} do
      PubSub.subscribe(test, topic)
      PubSub.subscribe(test, topic, sender: {CustomSender, :special})

      assert :ok = PubSub.broadcast(test, topic, :broadcast)

      assert_receive :broadcast
      assert_receive {:custom, :special, :broadcast}
      refute_received :broadcast
      refute_received {:custom, _, :broadcast}
    end
  end

  @tag pool_size: 4
  @tag registry_size: 2
  test "PubSub pool size can be configured separately from the Registry partitions",
       config do
    assert_ets_duplicate_count(config.pubsub, 2)

    assert :persistent_term.get(config.adapter_name) ==
             {Module.concat(config.adapter_name, "Group1"),
              Module.concat(config.adapter_name, "Group2"),
              Module.concat(config.adapter_name, "Group3"),
              Module.concat(config.adapter_name, "Group4")}
  end

  @tag pool_size: 3
  test "Registry partitions are configured with the same pool size as PubSub if not specified",
       config do
    assert_ets_duplicate_count(config.pubsub, 3)

    assert :persistent_term.get(config.adapter_name) ==
             {Module.concat(config.adapter_name, "Group1"),
              Module.concat(config.adapter_name, "Group2"),
              Module.concat(config.adapter_name, "Group3")}
  end

  defp assert_ets_duplicate_count(pubsub, count) do
    result = :ets.lookup_element(pubsub, -2, 2)

    if Version.match?(System.version(), ">= 1.19.0") do
      assert {{:duplicate, :pid}, ^count, _} = result
    else
      assert {:duplicate, ^count, _} = result
    end
  end
end
