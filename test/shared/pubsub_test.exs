defmodule Combo.PubSubTest do
  @moduledoc """
  Shared PubSub tests for distribution modules.

  ## Usage

  To test a distribution module, set `:test_distribution` in the `:combo_pubsub`
  application environment and require this file:

      # your_pubsub_distribution_test.exs
      Application.put_env(:combo_pubsub, :test_distribution, {Combo.PubSub.Distribution.PG, []})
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

  defmodule CustomDelivery do
    @behaviour Combo.PubSub.Delivery

    @impl true
    def deliver(pid, metadata, message, state) do
      Kernel.send(pid, {:custom, metadata, message})
      state
    end
  end

  setup config do
    distribution = Application.fetch_env!(:combo_pubsub, :test_distribution)
    start_supervised!({PubSub, name: config.test, distribution: distribution})

    opts = %{
      pubsub: config.test,
      topic: to_string(config.test),
      node: Combo.PubSub.node_name(config.test)
    }

    {:ok, opts}
  end

  test "node_name/1 returns the node name", config do
    assert is_atom(config.node) or is_binary(config.node)
  end

  describe "subscriptions and broadcasts" do
    test "subscribe and unsubscribe", config do
      pid = spawn_pid()
      assert subscribers(config, config.topic) |> length == 0
      assert rpc(pid, fn -> PubSub.subscribe(config.pubsub, config.topic) end)
      assert subscribers(config, config.topic) == [{pid, nil}]
      assert rpc(pid, fn -> PubSub.unsubscribe(config.pubsub, config.topic) end)
      assert subscribers(config, config.topic) |> length == 0
    end

    test "subscribe and unsubscribe with custom delivery", config do
      pid = spawn_pid()
      pid2 = spawn_pid()
      assert subscribers(config, config.topic) |> length == 0

      # Subscribe with the same delivery module and different metadata
      assert :ok =
               rpc(pid, fn ->
                 PubSub.subscribe(config.pubsub, config.topic,
                   delivery: {CustomDelivery, :custom}
                 )
               end)

      assert :ok =
               rpc(pid, fn ->
                 PubSub.subscribe(config.pubsub, config.topic, delivery: {CustomDelivery, :other})
               end)

      assert rpc(pid2, fn -> PubSub.subscribe(config.pubsub, config.topic) end)

      # Verify all subscriptions exist
      assert length(subscribers(config, config.topic)) == 3
      assert {pid, {CustomDelivery, :custom}} in subscribers(config, config.topic)
      assert {pid, {CustomDelivery, :other}} in subscribers(config, config.topic)
      assert {pid2, nil} in subscribers(config, config.topic)

      # Unsubscribe only the subscription with custom delivery with :custom metadata
      assert :ok =
               rpc(pid, fn ->
                 PubSub.unsubscribe(config.pubsub, config.topic,
                   delivery: {CustomDelivery, :custom}
                 )
               end)

      # Verify only :custom was removed, others remain
      assert length(subscribers(config, config.topic)) == 2
      assert {pid, {CustomDelivery, :other}} in subscribers(config, config.topic)
      assert {pid2, nil} in subscribers(config, config.topic)
      refute {pid, {CustomDelivery, :custom}} in subscribers(config, config.topic)
    end

    test "broadcast/3 and broadcast!/3 publish messages to each subscriber",
         config do
      PubSub.subscribe(config.pubsub, config.topic)
      :ok = PubSub.broadcast(config.pubsub, config.topic, :ping)
      assert_receive :ping
      :ok = PubSub.broadcast!(config.pubsub, config.topic, :ping)
      assert_receive :ping
    end

    test "broadcast/3 does not publish messages to other topic subscribers",
         config do
      PubSub.subscribe(config.pubsub, "unknown")

      Enum.each(0..10, fn _ ->
        rpc(spawn_pid(), fn -> PubSub.subscribe(config.pubsub, config.topic) end)
      end)

      :ok = PubSub.broadcast(config.pubsub, config.topic, :ping)
      refute_received :ping
    end

    test "broadcast_from/4 and broadcast_from!/4 skip the originating process", config do
      PubSub.subscribe(config.pubsub, config.topic)

      PubSub.broadcast_from(config.pubsub, self(), config.topic, :ping)
      refute_received :ping

      PubSub.broadcast_from!(config.pubsub, self(), config.topic, :ping)
      refute_received :ping
    end

    test "unsubscribe is a no-op for an unsubscribed topic", config do
      assert :ok = PubSub.unsubscribe(config.pubsub, config.topic)
      assert subscribers(config, config.topic) == []
    end

    test "direct_broadcast sends to given node", config do
      PubSub.subscribe(config.pubsub, config.topic)

      PubSub.direct_broadcast(config.node, config.pubsub, config.topic, :ping)
      assert_receive :ping

      PubSub.direct_broadcast!(config.node, config.pubsub, config.topic, :ping)
      assert_receive :ping
    end

    test "direct_broadcast sends to unknown node", config do
      PubSub.subscribe(config.pubsub, config.topic)

      PubSub.direct_broadcast(:"IDONTKNOW@127.0.0.1", config.pubsub, config.topic, :ping)
      refute_received :ping

      PubSub.direct_broadcast!(:"IDONTKNOW@127.0.0.1", config.pubsub, config.topic, :ping)
      refute_received :ping
    end

    test "local_broadcast sends to the current node", config do
      PubSub.subscribe(config.pubsub, config.topic)

      PubSub.local_broadcast(config.pubsub, config.topic, :ping)
      assert_receive :ping
    end

    test "local_broadcast_from/4 skips the originating process", config do
      PubSub.subscribe(config.pubsub, config.topic)

      PubSub.local_broadcast_from(config.pubsub, self(), config.topic, :ping)
      refute_received :ping
    end

    test "broadcast delivers to plain and custom delivery subscriptions", %{
      topic: topic,
      test: test
    } do
      PubSub.subscribe(test, topic)
      PubSub.subscribe(test, topic, delivery: {CustomDelivery, :special})

      assert :ok = PubSub.broadcast(test, topic, :broadcast)

      assert_receive :broadcast
      assert_receive {:custom, :special, :broadcast}
      refute_received :broadcast
      refute_received {:custom, _, :broadcast}
    end
  end
end
