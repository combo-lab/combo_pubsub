defmodule Combo.PubSub.Distribution do
  @moduledoc """
  Defines how PubSub messages are distributed across nodes.
  """

  @type node_name :: atom() | binary()
  @type distribution_name :: atom()
  @type distribution_ref :: {:distribution, module(), distribution_name()}

  ## Behaviour callbacks

  @doc """
  Returns the name the distribution module uses for the current node.
  """
  @callback node_name(distribution_name()) :: node_name()

  @doc """
  Returns a child specification for starting the distribution process and its dependencies.

  Besides the given options, the PubSub supervisor sets two keys in the options:

    * `:name` - the distribution instance's name, used to namespace its resources.
    * `:pubsub` - the name of the PubSub server it belongs to.

  """
  @callback child_spec(keyword()) :: Supervisor.child_spec()

  @doc """
  Broadcasts a message on the given topic to all other nodes in the cluster,
  except the current node itself.
  """
  @callback broadcast(
              distribution_name(),
              topic :: Combo.PubSub.topic(),
              message :: Combo.PubSub.message()
            ) :: :ok | {:error, term()}

  @doc """
  Broadcasts a message on the given topic to the specified node in the cluster.

  The specified node may be the current node.
  """
  @callback direct_broadcast(
              distribution_name(),
              node_name :: node_name(),
              topic :: Combo.PubSub.topic(),
              message :: Combo.PubSub.message()
            ) :: :ok | {:error, term()}

  ## Internal API for Combo.PubSub

  @doc false
  def broadcast(pubsub, topic, message) do
    {:distribution, distribution_module, distribution_name} = fetch_distribution_ref!(pubsub)
    distribution_module.broadcast(distribution_name, topic, message)
  end

  @doc false
  def direct_broadcast(pubsub, node_name, topic, message) do
    {:distribution, distribution_module, distribution_name} = fetch_distribution_ref!(pubsub)
    distribution_module.direct_broadcast(distribution_name, node_name, topic, message)
  end

  @doc false
  def node_name(pubsub) do
    {:distribution, distribution_module, distribution_name} = fetch_distribution_ref!(pubsub)
    distribution_module.node_name(distribution_name)
  end

  defp fetch_distribution_ref!(pubsub) do
    {:ok, distribution_ref} = Registry.meta(pubsub, :distribution_ref)
    distribution_ref
  end
end
