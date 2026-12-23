defmodule Combo.PubSub.DistributionTest do
  use ExUnit.Case, async: true

  alias Combo.PubSub

  defmodule TestDistribution do
    @behaviour Combo.PubSub.Distribution

    @impl true
    def ref(opts) do
      name =
        Keyword.get_lazy(opts, :name, fn ->
          Module.concat(Keyword.fetch!(opts, :pubsub), "Agent")
        end)

      {:agent, name}
    end

    @impl true
    def child_spec(opts) do
      {:agent, name} = ref(opts)
      owner = Keyword.fetch!(opts, :test_owner)
      result = Keyword.get(opts, :test_result, :ok)
      send(owner, {:distribution_opts, opts})

      %{
        id: __MODULE__,
        start: {Agent, :start_link, [fn -> {owner, result} end, [name: name]]}
      }
    end

    @impl true
    def node_name({:agent, name}), do: name

    @impl true
    def broadcast({:agent, name}, topic, message) do
      report(name, {:broadcast, name, topic, message})
    end

    @impl true
    def direct_broadcast({:agent, name}, node_name, topic, message) do
      report(name, {:direct_broadcast, name, node_name, topic, message})
    end

    defp report(distribution_name, event) do
      {owner, result} = Agent.get(distribution_name, & &1)
      send(owner, event)
      result
    end
  end

  defp start_pubsub!(result \\ :ok) do
    name = :"ps_distribution_#{:erlang.unique_integer([:positive])}"

    start_supervised!(
      {PubSub,
       name: name, distribution: {TestDistribution, test_owner: self(), test_result: result}}
    )

    {name, Module.concat(name, "Agent")}
  end

  test "the supervisor injects only the pubsub name" do
    pubsub = :distribution_options_test
    owner = self()

    start_supervised!(
      {PubSub,
       name: pubsub,
       registry: [partitions: 2],
       distribution: {TestDistribution, test_owner: owner, test_result: :ok}}
    )

    assert_receive {:distribution_opts, opts}

    assert Map.new(opts) == %{
             pubsub: pubsub,
             test_owner: owner,
             test_result: :ok
           }
  end

  test "a distribution can use its own name in its runtime reference" do
    pubsub = :custom_ref_test
    name = :custom_distribution_agent
    opts = [name: name, pubsub: :ignored, test_owner: self()]
    start_supervised!({PubSub, name: pubsub, distribution: {TestDistribution, opts}})

    assert_receive {:distribution_opts, received}
    assert received[:pubsub] == pubsub
    assert received[:name] == name
    assert PubSub.node_name(pubsub) == name
    assert :ok = PubSub.broadcast(pubsub, "topic", :ping)
    assert_receive {:broadcast, ^name, "topic", :ping}
  end

  test "broadcast/3 passes the distribution reference, topic and message and delivers locally" do
    {pubsub, distribution_name} = start_pubsub!()
    PubSub.subscribe(pubsub, "topic")

    :ok = PubSub.broadcast(pubsub, "topic", :hello)

    assert_receive {:broadcast, ^distribution_name, "topic", :hello}
    assert_receive :hello
    refute_receive :hello
  end

  test "broadcast_from/4 uses the same distribution callback and excludes the originating PID locally" do
    {pubsub, distribution_name} = start_pubsub!()
    PubSub.subscribe(pubsub, "topic")

    :ok = PubSub.broadcast_from(pubsub, self(), "topic", :hello)

    assert_receive {:broadcast, ^distribution_name, "topic", :hello}
    refute_receive :hello
  end

  test "direct_broadcast/4 passes the target node without dispatching locally" do
    {pubsub, distribution_name} = start_pubsub!()
    PubSub.subscribe(pubsub, "topic")
    target = :"target@127.0.0.1"

    :ok = PubSub.direct_broadcast(pubsub, target, "topic", :hello)

    assert_receive {:direct_broadcast, ^distribution_name, ^target, "topic", :hello}
    refute_receive :hello
  end

  test "distribution errors are returned without local delivery" do
    {pubsub, _distribution_name} = start_pubsub!({:error, :unavailable})
    PubSub.subscribe(pubsub, "topic")

    assert {:error, :unavailable} = PubSub.broadcast(pubsub, "topic", :hello)
    assert {:error, :unavailable} = PubSub.broadcast_from(pubsub, self(), "topic", :hello)
    assert {:error, :unavailable} = PubSub.direct_broadcast(pubsub, node(), "topic", :hello)

    refute_receive :hello
  end

  test "bang variants raise BroadcastError when distribution returns an error" do
    {pubsub, _distribution_name} = start_pubsub!({:error, :unavailable})

    assert_raise PubSub.BroadcastError, fn ->
      PubSub.broadcast!(pubsub, "topic", :hello)
    end

    assert_raise PubSub.BroadcastError, fn ->
      PubSub.broadcast_from!(pubsub, self(), "topic", :hello)
    end

    assert_raise PubSub.BroadcastError, fn ->
      PubSub.direct_broadcast!(pubsub, node(), "topic", :hello)
    end
  end
end
