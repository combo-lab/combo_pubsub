defmodule Combo.PubSub.Delivery do
  @moduledoc """
  Defines how messages are delivered to individual subscriptions.

  Pass `delivery: {module, metadata}` to `Combo.PubSub.subscribe/3` to customize
  local delivery for a subscription. The module receives the subscriber's PID,
  the subscription metadata, the broadcast message, and the accumulated state.

  For example, a delivery module can include a topic reference in each message
  to distinguish messages with the same format from different topics.

  ## Example

      defmodule MyDelivery do
        @behaviour Combo.PubSub.Delivery

        @impl true
        def deliver(pid, {:custom, topic}, message, state) do
          send(pid, {:pubsub_message, topic, message})
          state
        end
      end

      iex> Combo.PubSub.subscribe(MyApp.PubSub, "topic", delivery: {MyDelivery, {:custom, "topic"}})

  ## State and caching

  The state is an accumulator that can cache data across deliveries to different
  subscriptions. For example, a delivery module can serialize a message once,
  return the serialized data as state, and reuse it for subsequent subscribers.

  Each broadcast starts a separate accumulator for each delivery module in each
  `Registry` partition. The first `deliver/4` invocation receives `nil` and
  subsequent calls for that module within the same partition receive the previously
  returned value. State is not shared across partitions or retained between broadcasts.

  Subscriptions with different metadata but the same delivery module share the
  accumulator within a partition. If serialization depends on the metadata,
  key cached data by the relevant metadata, such as the serializer or format.

  After all deliveries in a `Registry` partition complete, the optional `finalize/1`
  callback is called once for each delivery module that was invoked and implements
  it, with its final accumulated state.
  This callback can release resources or flush work accumulated during delivery.
  Its return value is ignored. Delivery modules are finalized in no particular order.
  """

  @callback deliver(pid :: pid(), meta :: term(), message :: term(), state :: term()) :: term()

  @doc """
  Finalizes a delivery module's accumulated state after dispatch completes in a Registry partition.

  This callback is optional. Its return value is ignored.
  """
  @callback finalize(state :: term()) :: term()

  @optional_callbacks finalize: 1
end
