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

  ## Execution and failures

  `c:deliver/4` and `c:finalize/1` run synchronously in the process dispatching
  the message. Keep both callbacks fast and non-blocking. Leave business logic
  to the subscriber.

  For local broadcasts and the local part of a cluster broadcast, callbacks run
  in the caller. Exceptions propagate to the caller and interrupt dispatch.
  Some subscribers may already have received the message, and `c:finalize/1`
  is not guaranteed to run if delivery fails.

  With `Combo.PubSub.Distribution.PG`, incoming remote broadcasts and direct
  broadcasts (even to the current node) run callbacks in a PG worker. A slow
  callback delays subsequent messages on that worker. An unhandled exception
  crashes the worker, not the sender. The supervisor restarts the worker, but
  messages queued in its mailbox are lost.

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

  ## Behaviour callbacks

  @callback deliver(pid :: pid(), meta :: term(), message :: term(), state :: term()) :: term()

  @doc """
  Finalizes a delivery module's accumulated state after dispatch completes in a Registry partition.

  This callback is optional. Its return value is ignored.
  """
  @callback finalize(state :: term()) :: term()

  @optional_callbacks finalize: 1

  ## Internal API for Combo.PubSub.Dispatcher

  @doc false
  def deliver_entry({pid, {delivery_module, metadata}}, message, states)
      when is_atom(delivery_module) do
    state = Map.get(states, delivery_module)
    new_state = delivery_module.deliver(pid, metadata, message, state)
    Map.put(states, delivery_module, new_state)
  end

  def deliver_entry({pid, _delivery}, message, states) do
    send(pid, message)
    states
  end

  @doc false
  def finalize_all(states) do
    Enum.each(states, fn {delivery_module, state} ->
      if function_exported?(delivery_module, :finalize, 1) do
        delivery_module.finalize(state)
      end
    end)
  end
end
