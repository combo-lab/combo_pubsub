defmodule Combo.PubSub.AdapterTest do
  use ExUnit.Case, async: true

  alias Combo.PubSub

  defmodule TestAdapter do
    @behaviour Combo.PubSub.Adapter

    @impl true
    def child_spec(opts) do
      name = Keyword.fetch!(opts, :name)
      owner = Keyword.fetch!(opts, :test_owner)
      result = Keyword.get(opts, :test_result, :ok)
      send(owner, {:adapter_opts, opts})

      %{
        id: __MODULE__,
        start: {Agent, :start_link, [fn -> {owner, result} end, [name: name]]}
      }
    end

    @impl true
    def node_name(_adapter_name), do: node()

    @impl true
    def broadcast(adapter_name, topic, message) do
      report(adapter_name, {:broadcast, adapter_name, topic, message})
    end

    @impl true
    def direct_broadcast(adapter_name, node_name, topic, message) do
      report(adapter_name, {:direct_broadcast, adapter_name, node_name, topic, message})
    end

    defp report(adapter_name, event) do
      {owner, result} = Agent.get(adapter_name, & &1)
      send(owner, event)
      result
    end
  end

  defp start_pubsub!(result \\ :ok) do
    name = :"ps_adapter_#{:erlang.unique_integer([:positive])}"

    start_supervised!(
      {PubSub, name: name, adapter: {TestAdapter, test_owner: self(), test_result: result}}
    )

    {name, Module.concat(name, "Adapter")}
  end

  test "the adapter receives its own options and the supervisor-provided names" do
    pubsub = :adapter_options_test
    owner = self()
    adapter = Module.concat(pubsub, "Adapter")

    start_supervised!(
      {PubSub,
       name: pubsub,
       registry: [partitions: 2],
       adapter: {TestAdapter, test_owner: owner, test_result: :ok}}
    )

    assert_receive {:adapter_opts, opts}

    assert Map.new(opts) == %{
             name: adapter,
             pubsub: pubsub,
             test_owner: owner,
             test_result: :ok
           }
  end

  test "broadcast/3 passes the adapter name, topic and message and delivers locally" do
    {pubsub, adapter_name} = start_pubsub!()
    PubSub.subscribe(pubsub, "topic")

    :ok = PubSub.broadcast(pubsub, "topic", :hello)

    assert_receive {:broadcast, ^adapter_name, "topic", :hello}
    assert_receive :hello
    refute_receive :hello
  end

  test "broadcast_from/4 uses the same adapter callback and excludes the originating PID locally" do
    {pubsub, adapter_name} = start_pubsub!()
    PubSub.subscribe(pubsub, "topic")

    :ok = PubSub.broadcast_from(pubsub, self(), "topic", :hello)

    assert_receive {:broadcast, ^adapter_name, "topic", :hello}
    refute_receive :hello
  end

  test "direct_broadcast/4 passes the target node without dispatching locally" do
    {pubsub, adapter_name} = start_pubsub!()
    PubSub.subscribe(pubsub, "topic")
    target = :"target@127.0.0.1"

    :ok = PubSub.direct_broadcast(target, pubsub, "topic", :hello)

    assert_receive {:direct_broadcast, ^adapter_name, ^target, "topic", :hello}
    refute_receive :hello
  end

  test "adapter errors are returned without local delivery" do
    {pubsub, _adapter_name} = start_pubsub!({:error, :unavailable})
    PubSub.subscribe(pubsub, "topic")

    assert {:error, :unavailable} = PubSub.broadcast(pubsub, "topic", :hello)
    assert {:error, :unavailable} = PubSub.broadcast_from(pubsub, self(), "topic", :hello)
    assert {:error, :unavailable} = PubSub.direct_broadcast(node(), pubsub, "topic", :hello)

    refute_receive :hello
  end

  test "bang variants raise BroadcastError when the adapter returns an error" do
    {pubsub, _adapter_name} = start_pubsub!({:error, :unavailable})

    assert_raise PubSub.BroadcastError, fn ->
      PubSub.broadcast!(pubsub, "topic", :hello)
    end

    assert_raise PubSub.BroadcastError, fn ->
      PubSub.broadcast_from!(pubsub, self(), "topic", :hello)
    end

    assert_raise PubSub.BroadcastError, fn ->
      PubSub.direct_broadcast!(node(), pubsub, "topic", :hello)
    end
  end
end
