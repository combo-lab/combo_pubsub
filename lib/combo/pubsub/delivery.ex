defmodule Combo.PubSub.Delivery do
  @moduledoc """
  Defines the behaviour for customizing how messages are delivered to
  individual subscriptions.

  By default, `Combo.PubSub` sends each message directly to the subscriber's
  mailbox. Pass `delivery: {module, metadata}` to `Combo.PubSub.subscribe/3`
  to have PubSub call the module's `c:deliver/4` callback instead.

  ## Implementing a delivery module

  A process subscribed to several topics may need to know which topic a
  message came from. The following module uses the topic as subscription
  metadata and includes it in the message sent to the subscriber:

      defmodule TopicDelivery do
        @behaviour Combo.PubSub.Delivery

        @impl true
        def deliver(pid, topic, message, state) do
          send(pid, {:pubsub_message, topic, message})
          state
        end
      end

  Only subscriptions that use `TopicDelivery` receive the wrapped message.
  The publisher broadcasts the original message as usual:

      iex> alias Combo.PubSub
      iex> topic = "user:123"
      iex> PubSub.subscribe(:my_pubsub, topic, delivery: {TopicDelivery, topic})
      :ok
      iex> PubSub.broadcast(:my_pubsub, topic, {:user_update, %{id: 123}})
      :ok
      iex> receive do
      ...>   {:pubsub_message, topic, message} -> {topic, message}
      ...> end
      {"user:123", {:user_update, %{id: 123}}}

  ## State and caching

  Each broadcast starts with `nil` as the state for each delivery module in
  each local `Registry` partition. Within that partition, PubSub passes the
  value returned by `c:deliver/4` to the next call for the same module.
  State is not shared across partitions or retained between broadcasts.

  For example, a delivery module can serialize a message once per partition
  and reuse the result for subsequent subscribers. Subscriptions that use
  the same module share state even when their metadata differs. If the
  serialization format varies by subscription, cache each format separately.

  To flush a batch or release resources after dispatch completes in a
  partition, implement `c:finalize/1`.

  ## Execution and failures

  `c:deliver/4` and `c:finalize/1` run synchronously in the process dispatching
  the message. Keep both callbacks fast and non-blocking. Leave business logic
  to the subscriber.

  For local broadcasts and the local part of a cluster broadcast, callbacks run
  in the caller. Exceptions propagate to the caller and interrupt dispatch.
  Some subscribers may already have received the message, and `c:finalize/1`
  is not guaranteed to run if delivery fails.

  With `Combo.PubSub.Distribution.PG`, callbacks run in a PG worker for
  incoming remote broadcasts and all direct broadcasts, even those targeting
  the current node. A slow callback delays subsequent messages on that worker.
  An unhandled exception crashes the worker, not the sender. The supervisor
  restarts the worker, but messages queued in its mailbox are lost.
  """

  ## Behaviour callbacks

  @doc """
  Delivers `message` to the subscriber identified by `pid` and returns the
  updated state.

  `meta` is the metadata supplied with the `:delivery` option when subscribing.

  If the module does not need to accumulate state, return `state` unchanged.
  """
  @callback deliver(pid :: pid(), meta :: term(), message :: term(), state :: term()) :: term()

  @doc """
  Receives the final state after dispatch completes in a `Registry` partition.

  PubSub calls this optional callback once per partition in which the module
  delivered at least one message. Modules are finalized in no particular
  order. The return value is ignored.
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
