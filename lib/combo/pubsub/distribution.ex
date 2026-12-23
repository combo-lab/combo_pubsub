defmodule Combo.PubSub.Distribution do
  @moduledoc """
  Defines how PubSub messages are distributed across nodes.

  The PubSub supervisor passes the same options to `c:ref/1` and `c:child_spec/1`.
  It sets `:pubsub` to the PubSub server's name. The distribution module owns
  all other options, including `:name`, and names its own resources.
  """

  @type node_name :: atom() | binary()
  @type ref :: term()
  @type distribution_ref :: {module(), ref()}

  ## Behaviour callbacks

  @doc """
  Returns a child specification for starting the distribution and its dependencies.
  """
  @callback child_spec(keyword()) :: Supervisor.child_spec()

  @doc """
  Returns the reference passed to `c:node_name/1`, `c:broadcast/3` and
  `c:direct_broadcast/4`.

  Derive a lightweight reference from the options without starting processes or
  allocating resources. The reference is stored in the PubSub registry before
  the distribution starts and must remain valid across distribution restarts.
  For example, use a stable registered name rather than a worker PID.
  """
  @callback ref(keyword()) :: ref()

  @doc """
  Returns the name the distribution module uses for the current node.
  """
  @callback node_name(ref()) :: node_name()

  @doc """
  Broadcasts a message on the given topic to all other nodes in the cluster,
  except the current node itself.
  """
  @callback broadcast(
              ref(),
              topic :: Combo.PubSub.topic(),
              message :: Combo.PubSub.message()
            ) :: :ok | {:error, term()}

  @doc """
  Broadcasts a message on the given topic to the specified node in the cluster.

  The specified node may be the current node.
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
