defmodule Combo.PubSub.Distribution do
  @moduledoc """
  Defines how PubSub messages are distributed across nodes.
  """

  @type distribution_name :: atom()

  @doc """
  Returns the name the distribution module uses for the current node.
  """
  @callback node_name(distribution_name()) :: Combo.PubSub.node_name()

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
              node_name :: Combo.PubSub.node_name(),
              topic :: Combo.PubSub.topic(),
              message :: Combo.PubSub.message()
            ) :: :ok | {:error, term()}
end
