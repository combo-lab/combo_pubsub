defmodule Combo.PubSub do
  @moduledoc """
  Provides topic-based publish/subscribe messaging between processes
  on the same node or across a cluster.

  It uses Elixir's `Registry` to manage local subscriptions and
  a configurable distribution module to forward messages between nodes.

  ## When to use it

  The following content is important!

  `Combo.PubSub` does not guarantee message delivery. Use it for real-time
  notifications when subscribers can tolerate missed messages or recover
  the latest state from another source.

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

  @typedoc "The startup options of a PubSub server. See the module documentation for details."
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

  By default, messages go directly to the caller's mailbox. Each call creates
  a separate subscription, so subscribing twice to the same topic can result
  in duplicate messages.

  Use `unsubscribe/2` to remove all of the caller's subscriptions to `topic`
  or `unsubscribe/3` to remove only those matching a delivery pattern.

  ## Options

    * `:delivery` - a `{module, metadata}` tuple that customizes how messages
      are delivered to this subscription. See `Combo.PubSub.Delivery`.

  Raises `ArgumentError` if `:delivery` is not a two-element tuple with an
  atom as its first element.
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
  Removes all of the caller's subscriptions to `topic` on `pubsub`.

  This includes subscriptions with custom delivery. To remove only those
  matching a delivery pattern, use `unsubscribe/3`.
  """
  @spec unsubscribe(t(), topic()) :: :ok
  def unsubscribe(pubsub, topic) when is_atom(pubsub) and is_binary(topic) do
    Registry.unregister(pubsub, topic)
  end

  @doc """
  Removes the caller's subscriptions to `topic` on `pubsub` that match a
  delivery pattern.

  Subscriptions without custom delivery are unaffected. Returns `:ok` even
  if no subscriptions match. To remove all of the caller's subscriptions to
  `topic`, use `unsubscribe/2`.

  ## Options

    * `:delivery` (required) - a `{module, metadata}` pattern matching the
      delivery options passed to `subscribe/3`.

  Pass exactly one `:delivery` option. Missing, duplicate, unknown, or
  malformed options raise `ArgumentError` without removing any subscriptions.

  The pattern follows ETS match rules. For example, `{MyDelivery, :_}` matches
  any metadata for `MyDelivery`, while `{MyDelivery, {:custom, :_}}` matches
  metadata such as `{:custom, :fast}` and `{:custom, :slow}`.
  See `Registry.unregister_match/3` for details.

  ## Example

  Remove the `:fast` subscription and keep the `:slow` subscription:

      iex> alias Combo.PubSub
      iex> PubSub.subscribe(:my_pubsub, "user:123", delivery: {MyDelivery, :fast})
      :ok
      iex> PubSub.subscribe(:my_pubsub, "user:123", delivery: {MyDelivery, :slow})
      :ok
      iex> PubSub.unsubscribe(:my_pubsub, "user:123", delivery: {MyDelivery, :fast})
      :ok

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

  The configured distribution module forwards the message to other nodes
  before the caller delivers it to local subscribers. If the module returns
  `{:error, reason}`, this function returns the error and skips local delivery.
  """
  @spec broadcast(t(), topic(), message()) :: :ok | {:error, term()}
  def broadcast(pubsub, topic, message)
      when is_atom(pubsub) and is_binary(topic) do
    with :ok <- Distribution.broadcast(pubsub, topic, message) do
      Dispatcher.dispatch(pubsub, :none, topic, message)
    end
  end

  @doc """
  Like `broadcast/3`, but skips local subscriptions belonging to the process
  identified by `from`.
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
  Like `local_broadcast/3`, but skips subscriptions belonging to the process
  identified by `from`.

  It bypasses the configured distribution module.
  """
  @spec local_broadcast_from(t(), pid(), topic(), message()) :: :ok
  def local_broadcast_from(pubsub, from, topic, message)
      when is_atom(pubsub) and is_pid(from) and is_binary(topic) do
    Dispatcher.dispatch(pubsub, from, topic, message)
  end

  @doc """
  Broadcasts `message` to subscribers of `topic` only on the node identified
  by `node_name`.

  The configured distribution module handles delivery even when the target
  is the current node. To bypass it, use `local_broadcast/3`.
  """
  @spec direct_broadcast(t(), node_name(), topic(), message()) :: :ok | {:error, term()}
  def direct_broadcast(pubsub, node_name, topic, message)
      when is_atom(pubsub) and is_binary(topic) do
    Distribution.direct_broadcast(pubsub, node_name, topic, message)
  end

  @doc """
  Like `broadcast/3`, but raises `Combo.PubSub.BroadcastError` instead of
  returning `{:error, reason}`.
  """
  @spec broadcast!(t(), topic(), message()) :: :ok
  def broadcast!(pubsub, topic, message) do
    case broadcast(pubsub, topic, message) do
      :ok -> :ok
      {:error, error} -> raise BroadcastError, "broadcast failed: #{inspect(error)}"
    end
  end

  @doc """
  Like `broadcast_from/4`, but raises `Combo.PubSub.BroadcastError` instead of
  returning `{:error, reason}`.
  """
  @spec broadcast_from!(t(), pid(), topic(), message()) :: :ok
  def broadcast_from!(pubsub, from, topic, message) do
    case broadcast_from(pubsub, from, topic, message) do
      :ok -> :ok
      {:error, error} -> raise BroadcastError, "broadcast failed: #{inspect(error)}"
    end
  end

  @doc """
  Like `direct_broadcast/4`, but raises `Combo.PubSub.BroadcastError` instead of
  returning `{:error, reason}`.
  """
  @spec direct_broadcast!(t(), node_name(), topic(), message()) :: :ok
  def direct_broadcast!(pubsub, node_name, topic, message) do
    case direct_broadcast(pubsub, node_name, topic, message) do
      :ok -> :ok
      {:error, error} -> raise BroadcastError, "broadcast failed: #{inspect(error)}"
    end
  end

  @doc """
  Returns the identifier the configured distribution module uses for the
  current node.

  Use this identifier with `direct_broadcast/4` to target the current node.
  """
  @spec node_name(t()) :: node_name()
  defdelegate node_name(pubsub), to: Distribution
end
