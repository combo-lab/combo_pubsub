defmodule Combo.PubSub.Adapter do
  @moduledoc """
  Defines the behaviour for adapters that propagate messages between nodes.
  """

  @type adapter_name :: atom()

  @doc """
  Returns the name of the current node as identified by the adapter.
  """
  @callback node_name(adapter_name()) :: Combo.PubSub.node_name()

  @doc """
  Returns a child specification for starting the adapter and its dependencies.

  Receives the adapter's options with two keys set by the PubSub supervisor:

    * `:name` - the adapter's own name, used to namespace its resources.
    * `:pubsub` - the name of the PubSub server this adapter belongs to.

  """
  @callback child_spec(keyword()) :: Supervisor.child_spec()

  @doc """
  Broadcasts a message on the given topic to all other nodes in the cluster,
  except the current node itself.
  """
  @callback broadcast(
              adapter_name(),
              topic :: Combo.PubSub.topic(),
              message :: Combo.PubSub.message()
            ) :: :ok | {:error, term()}

  @doc """
  Broadcasts a message on the given topic to the specified node in the cluster.

  The specified node may be the current node.
  """
  @callback direct_broadcast(
              adapter_name(),
              node_name :: Combo.PubSub.node_name(),
              topic :: Combo.PubSub.topic(),
              message :: Combo.PubSub.message()
            ) :: :ok | {:error, term()}
end
