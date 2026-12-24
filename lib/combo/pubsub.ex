defmodule Combo.PubSub do
  @moduledoc """
  Provides topic-based publish/subscribe messaging across nodes.

  It uses Elixir's `Registry` to manage local subscriptions and
  a configurable distribution module to forward messages between nodes.

  ## Getting started

  To start a PubSub server, add `Combo.PubSub` to your supervision tree:

      children = [
        # ...
        {Combo.PubSub, name: :my_pubsub}
      ]

  By default, messages go directly to each subscriber's mailbox. Here the
  same process subscribes to a topic, broadcasts a message, and receives it:

      iex> alias Combo.PubSub
      iex> PubSub.subscribe(:my_pubsub, "user:123")
      :ok
      iex> PubSub.broadcast(:my_pubsub, "user:123", {:user_update, %{id: 123, name: "Shane"}})
      :ok
      iex> receive do
      ...>   {:user_update, user} -> user
      ...> end
      %{id: 123, name: "Shane"}

  ## Configuration

  Pass options alongside `Combo.PubSub` in your supervision tree:

      {Combo.PubSub,
       name: :my_pubsub,
       registry: [partitions: 4, group_by: :pid],
       distribution: {Combo.PubSub.Distribution.PG, pool_size: 4}}

    * `:name` (required) - the registered name of the PubSub server.
    * `:registry` - options for the local subscription registry. Defaults to
      `[]`. See the registry options below.
    * `:distribution` - the module that distributes messages across nodes,
      optionally paired with its options as `{module, options}`. Passing a
      module alone is equivalent to passing `{module, []}`. Defaults to
      `Combo.PubSub.Distribution.PG`.

  ### Registry options

    * `:partitions` - the number of local `Registry` partitions. Must be a
      positive integer. Defaults to one partition for every four online
      schedulers, rounded up.
    * `:group_by` - partition subscriptions by subscriber `:pid` (default) or
      topic `:key`. Use `:pid` for topics with many subscribers and `:key`
      for many topics with few subscribers each. `:key` requires Elixir
      v1.19 or later. See `Registry.start_link/1` for the trade-offs.

  ### Distribution options

  Each distribution module defines its own options.

  See `Combo.PubSub.Distribution.PG` for the default module's options or
  `Combo.PubSub.Distribution` to implement a custom distribution.
  """

  alias Combo.PubSub.Dispatcher
  alias Combo.PubSub.Distribution

  @typedoc "The registered name of a PubSub server, such as `:my_pubsub` or `MyPubSub`."
  @type t :: atom()

  @typedoc "A topic identifying a group of subscriptions, such as `\"users:123\"`."
  @type topic :: binary()

  @typedoc "The payload of a broadcast. It can be any Elixir term."
  @type message :: term()

  @typedoc "A node identifier used by the configured distribution module."
  @type node_name :: Distribution.node_name()

  @typedoc "An option controlling how the local Registry partitions subscriptions."
  @type registry_option :: {:partitions, pos_integer()} | {:group_by, :pid | :key}

  @typedoc "A distribution module, optionally paired with its startup options."
  @type distribution :: module() | {module(), keyword()}

  @typedoc "A PubSub server startup option. See the module documentation for defaults."
  @type option ::
          {:name, t()} | {:registry, [registry_option()]} | {:distribution, distribution()}

  defmodule BroadcastError do
    defexception [:message]

    def exception(msg) do
      %BroadcastError{message: "broadcast failed with #{inspect(msg)}"}
    end
  end

  @doc """
  Returns a child specification for starting a PubSub server.

  See the module documentation for configuration options.
  """
  @spec child_spec([option()]) :: Supervisor.child_spec()
  defdelegate child_spec(options), to: Combo.PubSub.Supervisor

  @doc """
  Subscribes the calling process to `topic` on `pubsub`.

  ## Duplicate Subscriptions

  Callers should only subscribe to a given topic a single time. Duplicate
  subscriptions for a Pid/topic pair are allowed and will cause duplicate
  events to be sent. However, when using `Combo.PubSub.unsubscribe/2`, all
  duplicate subscriptions will be dropped.

  ## Options

    * `:delivery` - specifies a custom delivery module and metadata for this
      subscription. See `Combo.PubSub.Delivery` for more information.
      When omitted, messages are sent directly to the subscriber's mailbox.
      When provided, the value must be a `{module, metadata}` tuple with an atom
      as the module; otherwise, `ArgumentError` is raised.

  """
  @spec subscribe(t(), topic(), keyword()) :: :ok | {:error, term()}
  def subscribe(pubsub, topic, opts \\ [])
      when is_atom(pubsub) and is_binary(topic) and is_list(opts) do
    meta =
      case Keyword.fetch(opts, :delivery) do
        {:ok, {mod, term}} when is_atom(mod) ->
          {mod, term}

        {:ok, other} ->
          raise ArgumentError,
                "expected :delivery to be a {module, metadata} tuple with an atom module, got: #{inspect(other)}"

        :error ->
          nil
      end

    case Registry.register(pubsub, topic, meta) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Removes all of the caller's subscriptions for the topic on the pubsub server.

  To remove only subscriptions matching a delivery pattern, use `unsubscribe/3`.
  """
  @spec unsubscribe(t(), topic()) :: :ok
  def unsubscribe(pubsub, topic) when is_atom(pubsub) and is_binary(topic) do
    Registry.unregister(pubsub, topic)
  end

  @doc """
  Removes the caller's subscriptions for the topic that match the given delivery pattern.

  Requires exactly one option, `delivery: {module, metadata}`, using the same
  tuple format as `subscribe/3`. Removes all of the caller's subscriptions for
  the topic whose delivery module and metadata match, preserving other subscriptions.

  Missing, duplicate, unknown, or malformed options raise `ArgumentError` without
  removing any subscriptions. To remove all subscriptions for the topic, use
  `unsubscribe/2` instead.

  Metadata is matched as an ETS match pattern, not only by equality.
  The atom `:_` matches any value, including within a nested pattern.
  For example, `{MyDelivery, :_}` matches any metadata for `MyDelivery`, while
  `{MyDelivery, {:custom, :_}}` matches metadata such as `{:custom, :fast}`
  and `{:custom, :slow}`. See `Registry.unregister_match/3` for details.

  Other processes' subscriptions, subscriptions to other topics, and plain
  subscriptions without custom delivery are not removed. If no subscriptions match,
  this function still returns `:ok`.

  ## Example

      iex> PubSub.subscribe(:my_pubsub, "users:123", delivery: {MyDelivery, :fast})
      :ok
      iex> PubSub.subscribe(:my_pubsub, "users:123", delivery: {MyDelivery, :slow})
      :ok
      iex> PubSub.unsubscribe(:my_pubsub, "users:123", delivery: {MyDelivery, :fast})
      :ok
      # Only the :fast subscription is removed, :slow remains active

  """
  @spec unsubscribe(t(), topic(), keyword()) :: :ok
  def unsubscribe(pubsub, topic, opts) when is_atom(pubsub) and is_binary(topic) do
    case opts do
      [delivery: {module, metadata}] when is_atom(module) ->
        Registry.unregister_match(pubsub, topic, {module, metadata})

      other ->
        raise ArgumentError,
              "expected exactly one :delivery option containing a {module, metadata} tuple with an atom module, got: #{inspect(other)}"
    end
  end

  @doc """
  Broadcasts `message` to subscribers of `topic` across the cluster.

  If distribution returns `{:error, reason}`, the error is returned without
  dispatching the message locally.
  """
  @spec broadcast(t(), topic(), message()) :: :ok | {:error, term()}
  def broadcast(pubsub, topic, message)
      when is_atom(pubsub) and is_binary(topic) do
    with :ok <- Distribution.broadcast(pubsub, topic, message) do
      Dispatcher.dispatch(pubsub, :none, topic, message)
    end
  end

  @doc """
  Like `broadcast/3`, but excludes the subscriber identified by `from`.
  """
  @spec broadcast_from(t(), pid(), topic(), message()) :: :ok | {:error, term()}
  def broadcast_from(pubsub, from, topic, message)
      when is_atom(pubsub) and is_pid(from) and is_binary(topic) do
    with :ok <- Distribution.broadcast(pubsub, topic, message) do
      Dispatcher.dispatch(pubsub, from, topic, message)
    end
  end

  @doc """
  Broadcasts `message` to subscribers of `topic` on the current node only.
  """
  @spec local_broadcast(t(), topic(), message()) :: :ok
  def local_broadcast(pubsub, topic, message)
      when is_atom(pubsub) and is_binary(topic) do
    Dispatcher.dispatch(pubsub, :none, topic, message)
  end

  @doc """
  Like `local_broadcast/3`, but excludes the subscriber identified by `from`.
  """
  @spec local_broadcast_from(t(), pid(), topic(), message()) :: :ok
  def local_broadcast_from(pubsub, from, topic, message)
      when is_atom(pubsub) and is_pid(from) and is_binary(topic) do
    Dispatcher.dispatch(pubsub, from, topic, message)
  end

  @doc """
  Broadcasts `message` to subscribers of `topic` on the node identified by `node_name`.

  For the current node, use `local_broadcast/3` to bypass the distribution module.
  """
  @spec direct_broadcast(t(), node_name(), topic(), message()) :: :ok | {:error, term()}
  def direct_broadcast(pubsub, node_name, topic, message)
      when is_atom(pubsub) and is_binary(topic) do
    Distribution.direct_broadcast(pubsub, node_name, topic, message)
  end

  @doc """
  Raising version of `broadcast/3`.
  """
  @spec broadcast!(t(), topic(), message()) :: :ok
  def broadcast!(pubsub, topic, message) do
    case broadcast(pubsub, topic, message) do
      :ok -> :ok
      {:error, error} -> raise BroadcastError, "broadcast failed: #{inspect(error)}"
    end
  end

  @doc """
  Raising version of `broadcast_from/4`.
  """
  @spec broadcast_from!(t(), pid(), topic(), message()) :: :ok
  def broadcast_from!(pubsub, from, topic, message) do
    case broadcast_from(pubsub, from, topic, message) do
      :ok -> :ok
      {:error, error} -> raise BroadcastError, "broadcast failed: #{inspect(error)}"
    end
  end

  @doc """
  Raising version of `direct_broadcast/4`.
  """
  @spec direct_broadcast!(t(), node_name(), topic(), message()) :: :ok
  def direct_broadcast!(pubsub, node_name, topic, message) do
    case direct_broadcast(pubsub, node_name, topic, message) do
      :ok -> :ok
      {:error, error} -> raise BroadcastError, "broadcast failed: #{inspect(error)}"
    end
  end

  @doc """
  Returns the node name of the pubsub server.
  """
  @spec node_name(t()) :: node_name()
  defdelegate node_name(pubsub), to: Distribution
end
