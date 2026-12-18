defmodule Combo.PubSub.DistributionTest do
  use ExUnit.Case, async: true

  alias Combo.PubSub

  defmodule TestDistribution do
    @behaviour Combo.PubSub.Distribution

    @impl true
    def child_spec(opts) do
      name = Keyword.fetch!(opts, :name)
      owner = Keyword.fetch!(opts, :test_owner)
      result = Keyword.get(opts, :test_result, :ok)
      send(owner, {:distribution_opts, opts})

      %{
        id: __MODULE__,
        start: {Agent, :start_link, [fn -> {owner, result} end, [name: name]]}
      }
    end

    @impl true
    def node_name(_distribution_name), do: node()

    @impl true
    def broadcast(distribution_name, topic, message) do
      report(distribution_name, {:broadcast, distribution_name, topic, message})
    end

    @impl true
    def direct_broadcast(distribution_name, node_name, topic, message) do
      report(distribution_name, {:direct_broadcast, distribution_name, node_name, topic, message})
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

    {name, Module.concat(name, "Distribution")}
  end

  test "the distribution module receives its own options and the supervisor-provided names" do
    pubsub = :distribution_options_test
    owner = self()
    distribution_name = Module.concat(pubsub, "Distribution")

    start_supervised!(
      {PubSub,
       name: pubsub,
       registry: [partitions: 2],
       distribution: {TestDistribution, test_owner: owner, test_result: :ok}}
    )

    assert_receive {:distribution_opts, opts}

    assert Map.new(opts) == %{
             name: distribution_name,
             pubsub: pubsub,
             test_owner: owner,
             test_result: :ok
           }
  end

  test "broadcast/3 passes the distribution name, topic and message and delivers locally" do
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

    :ok = PubSub.direct_broadcast(target, pubsub, "topic", :hello)

    assert_receive {:direct_broadcast, ^distribution_name, ^target, "topic", :hello}
    refute_receive :hello
  end

  test "distribution errors are returned without local delivery" do
    {pubsub, _distribution_name} = start_pubsub!({:error, :unavailable})
    PubSub.subscribe(pubsub, "topic")

    assert {:error, :unavailable} = PubSub.broadcast(pubsub, "topic", :hello)
    assert {:error, :unavailable} = PubSub.broadcast_from(pubsub, self(), "topic", :hello)
    assert {:error, :unavailable} = PubSub.direct_broadcast(node(), pubsub, "topic", :hello)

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
      PubSub.direct_broadcast!(node(), pubsub, "topic", :hello)
    end
  end
end
