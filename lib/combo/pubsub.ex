defmodule Combo.PubSub do
  @moduledoc """
  Distributed Pub/Sub system.

  ## Getting started

  To start a pubsub server, add `Combo.PubSub` to your supervision tree:

      children = [
        # ...
        {Combo.PubSub, name: :my_pubsub}
      ]

  You can now use the functions in this module to subscribe and broadcast
  messages:

      iex> alias Combo.PubSub

      iex> PubSub.subscribe(:my_pubsub, "user:123")
      :ok
      iex> Process.info(self(), :messages)
      {:messages, []}

      iex> PubSub.broadcast(:my_pubsub, "user:123", {:user_update, %{id: 123, name: "Shane"}})
      :ok
      iex> Process.info(self(), :messages)
      {:messages, [{:user_update, %{id: 123, name: "Shane"}}]}

  ## Adapters

  Adapters propagate messages between nodes. Select an adapter with the
  `:adapter` option when starting a PubSub server.

  The built-in adapter is `Combo.PubSub.Adapters.PG`, which is also the default.
  See its module doc for more information.

  And, see `Combo.PubSub.Adapter` for the behaviour required to implement
  a custom adapter.
  """

  @type node_name :: atom() | binary()
  @type t :: atom()
  @type topic :: binary()
  @type message :: term()

  @type registry_option :: {:partitions, pos_integer()} | {:group_by, :pid | :key}
  @type adapter :: module() | {module(), keyword()}
  @type option :: {:name, t()} | {:registry, [registry_option()]} | {:adapter, adapter()}

  defmodule BroadcastError do
    defexception [:message]

    def exception(msg) do
      %BroadcastError{message: "broadcast failed with #{inspect(msg)}"}
    end
  end

  @doc """
  Returns a child specification for pubsub with the given `options`.

  The `:name` is required as part of `options`. The remaining options
  are described below.

  ## Options

    * `:name` - the name of the pubsub server to be started.
    * `:registry` - local subscription storage options, for example
      `registry: [partitions: 4, group_by: :pid]`. See below.
    * `:adapter` - an adapter module or `{module, options}` tuple, for example
      `adapter: {Combo.PubSub.Adapters.PG, pool_size: 4}`. A module alone
      uses an empty options list. Defaults to `Combo.PubSub.Adapters.PG`.
      See the adapter's documentation for more information.

  ## Registry options

    * `:partitions` - a positive number of local `Registry` partitions.
      Defaults to one partition for every four online schedulers, rounded up.
    * `:group_by` - group subscriptions by subscriber `:pid` (default) or
      topic `:key`. Use `:pid` for topics with many subscribers and `:key`
      for many topics with few subscribers each. `:key` requires Elixir
      v1.19 or later. See `Registry.start_link/1` for the trade-offs.

  """
  @spec child_spec([option()]) :: Supervisor.child_spec()
  defdelegate child_spec(options), to: Combo.PubSub.Supervisor

  @doc """
  Subscribes the caller to the topic on the pubsub server.

  ## Arguments

    * `pubsub` - the name of the pubsub server.
    * `topic` - the topic to subscribe to, such as `"users:123"`.
    * `opts` - the optional list of options. See below.

  ## Duplicate Subscriptions

  Callers should only subscribe to a given topic a single time. Duplicate
  subscriptions for a Pid/topic pair are allowed and will cause duplicate
  events to be sent. However, when using `Combo.PubSub.unsubscribe/2`, all
  duplicate subscriptions will be dropped.

  ## Options

    * `:sender` - sets a custom `{module, metadata}` tuple that is called when
      broadcasting a message. See `Combo.PubSub.Sender` for more information.
      When omitted, messages are sent directly to the subscriber's mailbox.
      When provided, the value must be a `{module, metadata}` tuple with an atom
      as the module; otherwise, `ArgumentError` is raised.

  """
  @spec subscribe(t, topic, keyword) :: :ok | {:error, term}
  def subscribe(pubsub, topic, opts \\ [])
      when is_atom(pubsub) and is_binary(topic) and is_list(opts) do
    meta =
      case Keyword.fetch(opts, :sender) do
        {:ok, {mod, term}} when is_atom(mod) ->
          {mod, term}

        {:ok, other} ->
          raise ArgumentError,
                "expected :sender to be a {module, metadata} tuple with an atom module, got: #{inspect(other)}"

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

  To remove only subscriptions matching a sender, use `unsubscribe/3`.
  """
  @spec unsubscribe(t, topic) :: :ok
  def unsubscribe(pubsub, topic) when is_atom(pubsub) and is_binary(topic) do
    Registry.unregister(pubsub, topic)
  end

  @doc """
  Removes the caller's subscriptions for the topic that match the given sender.

  Requires exactly one option, `sender: {module, metadata}`, using the same
  tuple format as `subscribe/3`. Removes all of the caller's subscriptions for
  the topic whose sender module and metadata match, preserving other subscriptions.

  Missing, duplicate, unknown, or malformed options raise `ArgumentError` without
  removing any subscriptions. To remove all subscriptions for the topic, use
  `unsubscribe/2` instead.

  Metadata is matched as an ETS match pattern, not only by equality.
  The atom `:_` matches any value, including within a nested pattern.
  For example, `{MySender, :_}` matches any metadata for `MySender`, while
  `{MySender, {:custom, :_}}` matches metadata such as `{:custom, :fast}`
  and `{:custom, :slow}`. See `Registry.unregister_match/3` for details.

  Other processes' subscriptions, subscriptions to other topics, and plain
  subscriptions without a sender are not removed. If no subscriptions match,
  this function still returns `:ok`.

  ## Example

      iex> PubSub.subscribe(:my_pubsub, "users:123", sender: {MySender, :fast})
      :ok
      iex> PubSub.subscribe(:my_pubsub, "users:123", sender: {MySender, :slow})
      :ok
      iex> PubSub.unsubscribe(:my_pubsub, "users:123", sender: {MySender, :fast})
      :ok
      # Only the :fast subscription is removed, :slow remains active

  """
  @spec unsubscribe(t, topic, keyword) :: :ok
  def unsubscribe(pubsub, topic, opts) when is_atom(pubsub) and is_binary(topic) do
    case opts do
      [sender: {module, metadata}] when is_atom(module) ->
        Registry.unregister_match(pubsub, topic, {module, metadata})

      other ->
        raise ArgumentError,
              "expected exactly one :sender option containing a {module, metadata} tuple with an atom module, got: #{inspect(other)}"
    end
  end

  @doc """
  Broadcasts message on given topic across the whole cluster.

  ## Arguments

    * `pubsub` - the name of the pubsub server.
    * `topic` - the topic to broadcast to, such as `"users:123"`.
    * `message` - the payload of the broadcast.

  """
  @spec broadcast(t, topic, message) :: :ok | {:error, term}
  def broadcast(pubsub, topic, message)
      when is_atom(pubsub) and is_binary(topic) do
    {:ok, {adapter, name}} = Registry.meta(pubsub, :adapter)

    with :ok <- adapter.broadcast(name, topic, message) do
      dispatch(pubsub, :none, topic, message)
    end
  end

  @doc """
  Broadcasts message on given topic from the given process across the whole
  cluster.

  ## Arguments

    * `pubsub` - the name of the pubsub server.
    * `from` - the pid to send the message.
    * `topic` - the topic to broadcast to, such as `"users:123"`.
    * `message` - the payload of the broadcast.

  Broadcasts the message to all subscribers except for the process identified
  by `from`.
  """
  @spec broadcast_from(t, pid, topic, message) :: :ok | {:error, term}
  def broadcast_from(pubsub, from, topic, message)
      when is_atom(pubsub) and is_pid(from) and is_binary(topic) do
    {:ok, {adapter, name}} = Registry.meta(pubsub, :adapter)

    with :ok <- adapter.broadcast(name, topic, message) do
      dispatch(pubsub, from, topic, message)
    end
  end

  @doc """
  Broadcasts message on given topic only for the current node.

  ## Arguments

    * `pubsub` - the name of the pubsub server.
    * `topic` - the topic to broadcast to, such as `"users:123"`.
    * `message` - the payload of the broadcast.

  """
  @spec local_broadcast(t, topic, message) :: :ok
  def local_broadcast(pubsub, topic, message)
      when is_atom(pubsub) and is_binary(topic) do
    dispatch(pubsub, :none, topic, message)
  end

  @doc """
  Broadcasts message on given topic from a given process only for the current node.

  ## Arguments

    * `pubsub` - the name of the pubsub server.
    * `from` - the pid to send the message.
    * `topic` - the topic to broadcast to, such as `"users:123"`.
    * `message` - the payload of the broadcast.

  Broadcasts the message to all subscribers except for the process identified
  by `from`.
  """
  @spec local_broadcast_from(t, pid, topic, message) :: :ok
  def local_broadcast_from(pubsub, from, topic, message)
      when is_atom(pubsub) and is_pid(from) and is_binary(topic) do
    dispatch(pubsub, from, topic, message)
  end

  @doc """
  Broadcasts message on given topic to a given node.

  ## Arguments

    * `node_name` - the name of the target node.
    * `pubsub` - the name of the pubsub server.
    * `topic` - the topic to broadcast to, such as `"users:123"`.
    * `message` - the payload of the broadcast.

  **DO NOT** use this function if you wish to broadcast to the current
  node, as it is always serialized, use `local_broadcast/3` instead.
  """
  @spec direct_broadcast(node_name, t, topic, message) :: :ok | {:error, term}
  def direct_broadcast(node_name, pubsub, topic, message)
      when is_atom(pubsub) and is_binary(topic) do
    {:ok, {adapter, name}} = Registry.meta(pubsub, :adapter)
    adapter.direct_broadcast(name, node_name, topic, message)
  end

  @doc """
  Raising version of `broadcast/3`.
  """
  @spec broadcast!(t, topic, message) :: :ok
  def broadcast!(pubsub, topic, message) do
    case broadcast(pubsub, topic, message) do
      :ok -> :ok
      {:error, error} -> raise BroadcastError, "broadcast failed: #{inspect(error)}"
    end
  end

  @doc """
  Raising version of `broadcast_from/4`.
  """
  @spec broadcast_from!(t, pid, topic, message) :: :ok
  def broadcast_from!(pubsub, from, topic, message) do
    case broadcast_from(pubsub, from, topic, message) do
      :ok -> :ok
      {:error, error} -> raise BroadcastError, "broadcast failed: #{inspect(error)}"
    end
  end

  @doc """
  Raising version of `direct_broadcast/4`.
  """
  @spec direct_broadcast!(node_name, t, topic, message) :: :ok
  def direct_broadcast!(node_name, pubsub, topic, message) do
    case direct_broadcast(node_name, pubsub, topic, message) do
      :ok -> :ok
      {:error, error} -> raise BroadcastError, "broadcast failed: #{inspect(error)}"
    end
  end

  @doc """
  Returns the node name of the pubsub server.
  """
  @spec node_name(t) :: node_name
  def node_name(pubsub) do
    {:ok, {adapter, name}} = Registry.meta(pubsub, :adapter)
    adapter.node_name(name)
  end

  defp dispatch(pubsub, from, topic, message) do
    Registry.dispatch(pubsub, topic, {Combo.PubSub.Dispatcher, :dispatch, [from, message]})
    :ok
  end
end
