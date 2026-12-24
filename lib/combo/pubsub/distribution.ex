defmodule Combo.PubSub.Distribution do
  @moduledoc """
  Defines the behaviour for distributing PubSub messages across nodes.

  `Combo.PubSub` manages local subscriptions and delivers messages to local
  subscribers. A distribution module decides how to reach other nodes and
  forward messages to them. The default implementation is
  `Combo.PubSub.Distribution.PG`.

  ## Implementing a distribution

  The PubSub supervisor passes the same options to `c:ref/1` and `c:child_spec/1`,
  setting `:pubsub` to the PubSub server's name. Your distribution defines the
  remaining options and names its own resources.

  For example, a distribution that accepts a `:name` option can use the
  registered name of its transport as its runtime reference:

      @impl true
      def ref(opts), do: Keyword.fetch!(opts, :name)

  PubSub stores the reference in the local registry and passes it as the
  first argument to `c:node_name/1`, `c:broadcast/3`, and `c:direct_broadcast/4`.
  These callbacks run in the calling process, not in the distribution's
  supervised process.
  """

  @typedoc "A node identifier understood by the distribution module."
  @type node_name :: atom() | binary()

  @typedoc "The distribution-specific runtime reference returned by `c:ref/1`."
  @type ref :: term()

  @typedoc "The distribution module and its runtime reference, stored in the PubSub registry."
  @type distribution_ref :: {module(), ref()}

  ## Behaviour callbacks

  @doc """
  Returns a child specification for starting the distribution and its dependencies.

  The PubSub supervisor starts this child after the local registry.
  """
  @callback child_spec(keyword()) :: Supervisor.child_spec()

  @doc """
  Returns the reference passed to `c:node_name/1`, `c:broadcast/3` and
  `c:direct_broadcast/4`.

  Derive a lightweight reference from the options without starting processes or
  allocating resources. The reference is stored in the PubSub registry before
  the distribution starts and must remain valid across distribution restarts.
  """
  @callback ref(keyword()) :: ref()

  @doc """
  Returns the identifier for the current node as understood by `c:direct_broadcast/4`.
  """
  @callback node_name(ref()) :: node_name()

  @doc """
  Broadcasts a message on the given topic to all nodes in the cluster except
  the current node.
  """
  @callback broadcast(
              ref(),
              topic :: Combo.PubSub.topic(),
              message :: Combo.PubSub.message()
            ) :: :ok | {:error, term()}

  @doc """
  Broadcasts a message on the given topic to the specified node in the cluster.

  The specified node can be the current node.
  """
  @callback direct_broadcast(
              ref(),
              node_name :: node_name(),
              topic :: Combo.PubSub.topic(),
              message :: Combo.PubSub.message()
            ) :: :ok | {:error, term()}

  ## Internal API for Combo.PubSub

  @doc false
  def broadcast(pubsub, topic, message) do
    {module, ref} = fetch_distribution_ref!(pubsub)
    module.broadcast(ref, topic, message)
  end

  @doc false
  def direct_broadcast(pubsub, node_name, topic, message) do
    {module, ref} = fetch_distribution_ref!(pubsub)
    module.direct_broadcast(ref, node_name, topic, message)
  end

  @doc false
  def node_name(pubsub) do
    {module, ref} = fetch_distribution_ref!(pubsub)
    module.node_name(ref)
  end

  @spec fetch_distribution_ref!(Combo.PubSub.t()) :: distribution_ref()
  defp fetch_distribution_ref!(pubsub) do
    {:ok, distribution_ref} = Registry.meta(pubsub, :distribution_ref)
    distribution_ref
  end
end
