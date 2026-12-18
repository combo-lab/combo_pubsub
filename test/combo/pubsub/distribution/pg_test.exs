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
      :ok = PubSub.direct_broadcast(node(), pubsub, "topic", :ping)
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
end
