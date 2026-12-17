defmodule Combo.PubSub.UnitTest do
  use ExUnit.Case, async: true

  alias Combo.PubSub
  alias Combo.PubSub.Adapters.PG

  describe "child_spec/1" do
    test "expects a name" do
      {:error, {{:EXIT, {exception, _}}, _}} = start_supervised({Combo.PubSub, []})

      assert Exception.message(exception) ==
               "the :name option is required when starting Combo.PubSub"
    end

    test "registry partitions default to one per four online schedulers" do
      pubsub = name()
      start_supervised!({PubSub, name: pubsub})

      assert Supervisor.count_children(pubsub).active == ceil(System.schedulers_online() / 4)
    end

    test "rejects unknown registry options" do
      assert_raise ArgumentError, fn ->
        Combo.PubSub.Supervisor.init(name: name(), registry: [partition: 2])
      end
    end

    test "registry :partitions sets the number of registry partitions" do
      pubsub = name()
      start_supervised!({PubSub, name: pubsub, registry: [partitions: 3]})

      assert Supervisor.count_children(pubsub).active == 3
    end

    test "an adapter module uses its default options" do
      pubsub = name()
      start_supervised!({PubSub, name: pubsub, adapter: PG})
      assert PubSub.node_name(pubsub) == node()
    end

    test "PG starts the configured number of broadcast groups" do
      pubsub = name()
      start_supervised!({PubSub, name: pubsub, adapter: {PG, pool_size: 3}})
      adapter = Module.concat(pubsub, "Adapter")
      assert tuple_size(:persistent_term.get(adapter)) == 3
    end

    test "PG rejects unknown options" do
      assert_raise ArgumentError, ~r/pool_sizes/, fn ->
        PG.start_link(name: name(), pubsub: name(), pool_sizes: 2)
      end
    end

    test "PG requires positive integer pool sizes" do
      for key <- [:pool_size, :broadcast_pool_size], value <- [0, -1, 1.5] do
        adapter_opts = Keyword.put([pool_size: 2], key, value)
        opts = [name: name(), adapter: {PG, adapter_opts}]

        assert {:error, {{:shutdown, {:failed_to_start_child, PG, message}}, _}} =
                 start_supervised({PubSub, opts})

        assert message == "the #{inspect(key)} option must be a positive integer"
      end
    end

    test "pool_size can't be smaller than broadcast_pool_size" do
      opts = [name: name(), adapter: {PG, pool_size: 1, broadcast_pool_size: 2}]

      {:error, {{:shutdown, {:failed_to_start_child, Combo.PubSub.Adapters.PG, message}}, _}} =
        start_supervised({Combo.PubSub, opts})

      assert ^message =
               "the :pool_size option must be greater than or equal to the :broadcast_pool_size option"
    end

    defp name do
      :"#{__MODULE__}_#{:crypto.strong_rand_bytes(8) |> Base.encode16()}"
    end
  end

  describe ":sender" do
    defmodule TestSender do
      @behaviour Combo.PubSub.Sender

      @impl true
      def send(pid, meta, message, state) do
        # state doubles as a call counter so tests can observe accumulation
        count = (state || 0) + 1
        Kernel.send(pid, {:sent, meta, message, state})
        count
      end

      @impl true
      def finalize(state) do
        Kernel.send(self(), {:finalized, __MODULE__, state})
      end
    end

    defmodule OtherSender do
      @behaviour Combo.PubSub.Sender

      @impl true
      def send(pid, meta, message, state) do
        Kernel.send(pid, {:other_sent, meta, message})
        state
      end
    end

    defp start_pubsub!(opts \\ []) do
      name = :"ps_sender_#{:erlang.unique_integer([:positive])}"
      start_supervised!({PubSub, [name: name] ++ opts})
      name
    end

    defp spawn_subscriber(name, topic, opts \\ []) do
      parent = self()

      pid =
        spawn_link(fn ->
          :ok = PubSub.subscribe(name, topic, opts)
          send(parent, {:subscribed, self()})
          receive do: (msg -> send(parent, {self(), msg}))
        end)

      assert_receive {:subscribed, ^pid}
      pid
    end

    defp subscribe_from_new_process(name, sender) do
      parent = self()

      spawn_link(fn ->
        PubSub.subscribe(name, "topic", sender: sender)
        send(parent, :subscribed)
        receive do: ({:sent, _, _, state} -> send(parent, {:state, state}))
      end)

      assert_receive :subscribed
    end

    test "subscribe/3 rejects invalid sender values without registering a subscription" do
      name = start_pubsub!()

      invalid_senders = [
        nil,
        false,
        :invalid,
        TestSender,
        [],
        {TestSender},
        {TestSender, :meta, :extra},
        {"MySender", :meta},
        {123, :meta}
      ]

      for sender <- invalid_senders do
        assert_raise ArgumentError,
                     "expected :sender to be a {module, metadata} tuple with an atom module, got: #{inspect(sender)}",
                     fn -> PubSub.subscribe(name, "topic", sender: sender) end

        assert Registry.lookup(name, "topic") == []
      end
    end

    test "subscribe/3 accepts a sender with nil metadata" do
      name = start_pubsub!(registry: [partitions: 1])

      assert :ok = PubSub.subscribe(name, "topic", sender: {TestSender, nil})
      :ok = PubSub.broadcast(name, "topic", :hello)

      assert_receive {:sent, nil, :hello, nil}
      refute_receive :hello
    end

    test "broadcast/3 delivers directly" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic")

      assert :ok = PubSub.broadcast(name, "topic", :hello)
      assert_received :hello
      refute_received :hello
    end

    test "broadcast/3 delivers through the sender" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})

      assert :ok = PubSub.broadcast(name, "topic", :hello)
      assert_received {:sent, :meta, :hello, nil}
      assert_received {:finalized, TestSender, 1}
      refute_received :hello
      refute_received {:sent, _, _, _}
      refute_received {:finalized, _, _}
    end

    test "broadcast!/3 delivers directly" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic")

      assert :ok = PubSub.broadcast!(name, "topic", :hello)
      assert_received :hello
      refute_received :hello
    end

    test "broadcast!/3 delivers through the sender" do
      name = start_pubsub!(registry: [partitions: 1])
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})

      assert :ok = PubSub.broadcast!(name, "topic", :hello)

      assert_received {:sent, :meta, :hello, nil}
      assert_received {:finalized, TestSender, 1}
      refute_received :hello
      refute_received {:sent, _, _, _}
      refute_received {:finalized, _, _}
    end

    test "delivers exactly once per subscription" do
      name = start_pubsub!()

      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})
      PubSub.broadcast(name, "topic", :hello)

      assert_receive {:sent, :meta, :hello, _}
      refute_received {:sent, :meta, :hello, _}
    end

    test "plain subscribers are delivered exactly once" do
      name = start_pubsub!()

      PubSub.subscribe(name, "topic")
      PubSub.broadcast(name, "topic", :hello)

      assert_receive :hello
      refute_received :hello
    end

    test "state accumulates across subscriptions within a registry partition" do
      name = start_pubsub!(registry: [partitions: 1])
      for _ <- 1..3, do: subscribe_from_new_process(name, {TestSender, :meta})

      PubSub.broadcast(name, "topic", :hello)

      states =
        for _ <- 1..3 do
          assert_receive {:state, state}
          state
        end

      # first call gets nil, each subsequent call sees the previous return value
      assert MapSet.new(states) == MapSet.new([nil, 1, 2])
    end

    test "broadcast invokes optional finalization once with the accumulated state" do
      name = start_pubsub!(registry: [partitions: 1])
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})
      PubSub.subscribe(name, "topic", sender: {OtherSender, :other})
      PubSub.subscribe(name, "topic")

      assert :ok = PubSub.broadcast(name, "topic", :hello)

      assert_received {:sent, :meta, :hello, nil}
      assert_received {:sent, :meta, :hello, 1}
      assert_received {:other_sent, :other, :hello}
      assert_received :hello
      assert_received {:finalized, TestSender, 2}
      refute_received {:finalized, _, _}
    end

    test "state does not carry across registry partitions" do
      # Registry.dispatch/3 invokes the dispatch function once per partition
      # (concurrently), so each partition starts its accumulator over at nil.
      name = start_pubsub!(registry: [partitions: 2])
      for _ <- 1..20, do: subscribe_from_new_process(name, {TestSender, :meta})

      PubSub.broadcast(name, "topic", :hello)

      states =
        for _ <- 1..20 do
          assert_receive {:state, state}
          state
        end

      # more than one partition holds subscribers, so nil is seen more than once
      assert Enum.count(states, &is_nil/1) == 2
    end

    test "senders and plain subscribers coexist on one topic" do
      name = start_pubsub!()
      parent = self()

      spawn_link(fn ->
        PubSub.subscribe(name, "topic")
        send(parent, :subscribed)
        receive do: (msg -> send(parent, {:plain, msg}))
      end)

      assert_receive :subscribed
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})
      PubSub.broadcast(name, "topic", :hello)

      assert_receive {:sent, :meta, :hello, nil}
      assert_receive {:plain, :hello}
    end

    # DONE
    test "broadcast_from/4 dispatches messages directly, and skips the broadcasting process" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic")
      other = spawn_subscriber(name, "topic")

      :ok = PubSub.broadcast_from(name, self(), "topic", :hello)

      refute_receive :hello
      assert_receive {^other, :hello}
      refute_receive {^other, _}
    end

    # DONE
    test "broadcast_from/4 dispatches messages through the sender, and skips the broadcasting process" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})
      other = spawn_subscriber(name, "topic", sender: {TestSender, :meta})

      :ok = PubSub.broadcast_from(name, self(), "topic", :hello)

      refute_receive {:sent, _, _, _}
      assert_receive {^other, {:sent, :meta, :hello, _}}
      refute_receive {^other, _}
    end

    # DONE
    test "broadcast_from!/4 dispatches messages directly, and skips the broadcasting process" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic")
      other = spawn_subscriber(name, "topic")

      :ok = PubSub.broadcast_from!(name, self(), "topic", :hello)

      refute_receive :hello
      assert_receive {^other, :hello}
      refute_receive {^other, _}
    end

    # DONE
    test "broadcast_from!/4 dispatches messages through the sender, and skips the broadcasting process" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})
      other = spawn_subscriber(name, "topic", sender: {TestSender, :meta})

      :ok = PubSub.broadcast_from!(name, self(), "topic", :hello)

      refute_receive {:sent, _, _, _}
      assert_receive {^other, {:sent, :meta, :hello, _}}
      refute_receive {^other, _}
    end

    # DONE
    test "local_broadcast/3 dispatches messages directly" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic")

      :ok = PubSub.local_broadcast(name, "topic", :hello)

      assert_receive :hello
      refute_receive :hello
    end

    # DONE
    test "local_broadcast/3 dispatches messages through the sender" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})

      :ok = PubSub.local_broadcast(name, "topic", :hello)

      assert_receive {:sent, :meta, :hello, nil}
      refute_receive {:sent, _, _, _}
    end

    # DONE
    test "local_broadcast_from/4 dispatches messages directly, and skips the broadcasting process" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic")
      other = spawn_subscriber(name, "topic")

      :ok = PubSub.local_broadcast_from(name, self(), "topic", :hello)

      refute_receive :hello
      assert_receive {^other, :hello}
      refute_receive {^other, _}
    end

    # DONE
    test "local_broadcast_from/4 dispatches messages through the sender, and skips the broadcasting process" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})
      other = spawn_subscriber(name, "topic", sender: {TestSender, :meta})

      :ok = PubSub.local_broadcast_from(name, self(), "topic", :hello)

      refute_receive {:sent, _, _, _}
      assert_receive {^other, {:sent, :meta, :hello, nil}}
      refute_receive {^other, _}
    end

    # DONE
    test "direct_broadcast/4 dispatches messages directly" do
      pubsub = start_pubsub!()
      PubSub.subscribe(pubsub, "topic")

      :ok = PubSub.direct_broadcast(PubSub.node_name(pubsub), pubsub, "topic", :hello)

      assert_receive :hello
      refute_receive :hello
    end

    # DONE
    test "direct_broadcast/4 dispatches messages through the sender" do
      pubsub = start_pubsub!()
      PubSub.subscribe(pubsub, "topic", sender: {TestSender, :meta})

      :ok = PubSub.direct_broadcast(PubSub.node_name(pubsub), pubsub, "topic", :hello)

      assert_receive {:sent, :meta, :hello, nil}
      refute_receive {:sent, _, _, _}
    end

    # DONE
    test "direct_broadcast!/4 dispatches messages directly" do
      pubsub = start_pubsub!()
      PubSub.subscribe(pubsub, "topic")

      :ok = PubSub.direct_broadcast!(PubSub.node_name(pubsub), pubsub, "topic", :hello)

      assert_receive :hello
      refute_receive :hello
    end

    # DONE
    test "direct_broadcast!/4 dispatches messages through the sender" do
      pubsub = start_pubsub!()
      PubSub.subscribe(pubsub, "topic", sender: {TestSender, :meta})

      :ok = PubSub.direct_broadcast!(PubSub.node_name(pubsub), pubsub, "topic", :hello)

      assert_receive {:sent, :meta, :hello, nil}
      refute_receive {:sent, _, _, _}
    end

    test "unsubscribe removes the sender subscription" do
      name = start_pubsub!()

      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})
      PubSub.unsubscribe(name, "topic")
      PubSub.broadcast(name, "topic", :hello)

      refute_received {:sent, :meta, :hello, _}
    end

    test "unsubscribe/3 removes only the caller's matching sender subscriptions" do
      name = start_pubsub!(registry: [partitions: 1])
      parent = self()

      spawn_link(fn ->
        PubSub.subscribe(name, "topic", sender: {TestSender, :fast})
        send(parent, :subscribed)
        receive do: (msg -> send(parent, {:other_subscriber, msg}))
      end)

      assert_receive :subscribed

      PubSub.subscribe(name, "topic", sender: {TestSender, :fast})
      PubSub.subscribe(name, "topic", sender: {TestSender, :fast})
      PubSub.subscribe(name, "topic", sender: {TestSender, :slow})
      PubSub.subscribe(name, "topic", sender: {OtherSender, :fast})
      PubSub.subscribe(name, "topic")
      PubSub.subscribe(name, "other_topic", sender: {TestSender, :fast})

      assert :ok = PubSub.unsubscribe(name, "topic", sender: {TestSender, :fast})
      PubSub.local_broadcast(name, "topic", :hello)

      assert_receive {:sent, :slow, :hello, _}
      assert_receive {:other_sent, :fast, :hello}
      assert_receive :hello
      assert_receive {:other_subscriber, {:sent, :fast, :hello, _}}
      refute_received {:sent, :fast, :hello, _}

      PubSub.local_broadcast(name, "other_topic", :other_hello)
      assert_receive {:sent, :fast, :other_hello, nil}
    end

    test "unsubscribe/3 matches metadata patterns" do
      name = start_pubsub!(registry: [partitions: 1])

      PubSub.subscribe(name, "topic", sender: {TestSender, {:custom, :fast}})
      PubSub.subscribe(name, "topic", sender: {TestSender, {:custom, :slow}})
      PubSub.subscribe(name, "topic", sender: {TestSender, :other})

      assert :ok = PubSub.unsubscribe(name, "topic", sender: {TestSender, {:custom, :_}})
      PubSub.local_broadcast(name, "topic", :hello)

      assert_receive {:sent, :other, :hello, nil}
      refute_received {:sent, {:custom, _}, :hello, _}

      assert :ok = PubSub.unsubscribe(name, "topic", sender: {TestSender, :_})
      PubSub.local_broadcast(name, "topic", :after_unsubscribe)
      refute_received {:sent, _, :after_unsubscribe, _}
    end

    test "unsubscribe/3 rejects invalid options without removing subscriptions" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic")
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})
      subscriptions = MapSet.new(Registry.lookup(name, "topic"))

      invalid_options = [
        [],
        nil,
        :invalid,
        [sender: nil],
        [sender: TestSender],
        [sender: {"MySender", :meta}],
        [sender: {TestSender}],
        [sender: {TestSender, :meta, :extra}],
        [sendre: {TestSender, :meta}],
        [sender: {TestSender, :meta}, unknown: true],
        [sender: {TestSender, :meta}, sender: {TestSender, :other}]
      ]

      for opts <- invalid_options do
        assert_raise ArgumentError, fn -> PubSub.unsubscribe(name, "topic", opts) end
        assert MapSet.new(Registry.lookup(name, "topic")) == subscriptions
      end

      :ok = PubSub.local_broadcast(name, "topic", :hello)
      assert_receive :hello
      assert_receive {:sent, :meta, :hello, nil}
    end

    test "unsubscribe/3 with no match leaves subscriptions active" do
      name = start_pubsub!()
      PubSub.subscribe(name, "topic", sender: {TestSender, :meta})

      assert :ok = PubSub.unsubscribe(name, "topic", sender: {TestSender, :missing})
      PubSub.local_broadcast(name, "topic", :hello)

      assert_receive {:sent, :meta, :hello, nil}
    end
  end

  describe "group_by" do
    test "defaults to :pid, delivering one message per subscription" do
      name = :"ps_default_group_#{:erlang.unique_integer([:positive])}"
      start_supervised!({PubSub, name: name})

      assert :ok = PubSub.subscribe(name, "topic")
      assert :ok = PubSub.subscribe(name, "topic")

      PubSub.broadcast(name, "topic", :hello)

      assert_receive :hello
      assert_receive :hello
    end

    test ":pid delivers one message per subscription" do
      name = :"ps_pid_#{:erlang.unique_integer([:positive])}"
      start_supervised!({PubSub, name: name, registry: [group_by: :pid]})

      assert :ok = PubSub.subscribe(name, "topic")
      assert :ok = PubSub.subscribe(name, "topic")

      PubSub.broadcast(name, "topic", :hello)

      assert_receive :hello
      assert_receive :hello
    end

    test "raises ArgumentError on an invalid value" do
      name = :"ps_bad_#{:erlang.unique_integer([:positive])}"

      {:error, {{%ArgumentError{} = exception, _stacktrace}, _child_info}} =
        start_supervised({PubSub, name: name, registry: [group_by: :bogus]})

      assert Exception.message(exception) =~ "invalid :group_by option"
      assert Exception.message(exception) =~ ":bogus"
    end

    if Version.match?(System.version(), ">= 1.19.0") do
      test ":key delivers one message per subscription (Elixir 1.19+)" do
        name = :"ps_key_#{:erlang.unique_integer([:positive])}"
        start_supervised!({PubSub, name: name, registry: [group_by: :key]})

        assert :ok = PubSub.subscribe(name, "topic")
        assert :ok = PubSub.subscribe(name, "topic")

        PubSub.broadcast(name, "topic", :hello)

        assert_receive :hello
        assert_receive :hello
      end
    end
  end
end
