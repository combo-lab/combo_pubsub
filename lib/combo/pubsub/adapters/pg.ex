defmodule Combo.PubSub.Adapters.PG do
  @moduledoc """
  The adapter based on `:pg`.

  It uses Distributed Erlang and `:pg` to propagate messages between connected
  nodes. Its `:pool_size` option controls the number of adapter workers per node
  and defaults to `1`.

  Configure the same `:pool_size` on all nodes, except during the staged migration
  described below. Avoid deriving it from `System.schedulers_online/0`, since
  nodes may have different numbers of schedulers.

  ## Safe pool size migration (when using `Combo.PubSub.Adapters.PG` adapter)

  When you need to change the pool size in a running cluster, you can use the
  `broadcast_pool_size` option to ensure no messages are lost during deployment.
  This is particularly important when increasing the pool size.

  Here's how to safely increase the pool size from 1 to 2:

  1. Initial state - Current configuration with `pool_size: 1`:
  ```elixir
  {Combo.PubSub, name: :my_pubsub, pool_size: 1}
  ```

  ```mermaid
  graph TD
      subgraph "Initial State"
          subgraph "Node 1"
              A1[Shard 1<br/>Broadcast & Receive]
          end
          subgraph "Node 2"
              B1[Shard 1<br/>Broadcast & Receive]
          end
          A1 <--> B1
      end
  ```

  2. First deployment - Set the new pool size but keep broadcasting on the old size:
  ```elixir
  {Combo.PubSub, name: :my_pubsub, pool_size: 2, broadcast_pool_size: 1}
  ```

  ```mermaid
  graph TD
      subgraph "First Deployment"
          subgraph "Node 1"
              A1[Shard 1<br/>Broadcast & Receive]
              A2[Shard 2<br/>Broadcast & Receive]
          end
          subgraph "Node 2"
              B1[Shard 1<br/>Broadcast & Receive]
              B2[Shard 2<br/>Receive Only]
          end
          A1 <--> B1
          A2 --> B2
      end
  ```

  3. Final deployment - All nodes running with new pool size:
  ```elixir
  {Combo.PubSub, name: :my_pubsub, pool_size: 2}
  ```

  ```mermaid
  graph TD
      subgraph "Final State"
          subgraph "Node 1"
              A1[Shard 1<br/>Broadcast & Receive]
              A2[Shard 2<br/>Broadcast & Receive]
          end
          subgraph "Node 2"
              B1[Shard 1<br/>Broadcast & Receive]
              B2[Shard 2<br/>Broadcast & Receive]
          end
          A1 <--> B1
          A2 <--> B2
      end
  ```

  This two-step process ensures that:

  - All nodes can receive messages from both old and new pool sizes.
  - No messages are lost during the transition.
  - The cluster remains fully functional throughout the deployment.

  To decrease the pool size, follow the same process in reverse order.
  """

  @behaviour Combo.PubSub.Adapter
  use Supervisor

  ## Adapter callbacks

  @impl true
  def node_name(_), do: node()

  @impl true
  def broadcast(adapter_name, topic, message) do
    pids = pg_members(group(adapter_name))
    message = forward_to_local(topic, message)

    for pid <- pids, node(pid) != node() do
      send(pid, message)
    end

    :ok
  end

  @impl true
  def direct_broadcast(adapter_name, node_name, topic, message) do
    send({group(adapter_name), node_name}, forward_to_local(topic, message))
    :ok
  end

  defp forward_to_local(topic, message) do
    {:forward_to_local, topic, message}
  end

  defp group(adapter_name) do
    groups = :persistent_term.get(adapter_name)
    elem(groups, :erlang.phash2(self(), tuple_size(groups)))
  end

  defp pg_members(group) do
    :pg.get_members(Combo.PubSub, group)
  end

  ## Supervisor callbacks

  @doc false
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    pool_size = Keyword.get(opts, :pool_size, 1)
    broadcast_pool_size = Keyword.get(opts, :broadcast_pool_size, pool_size)

    if pool_size >= broadcast_pool_size do
      adapter_name = Keyword.fetch!(opts, :adapter_name)

      Supervisor.start_link(__MODULE__, {name, adapter_name, pool_size, broadcast_pool_size},
        name: :"#{adapter_name}_supervisor"
      )
    else
      {:error,
       "the :pool_size option must be greater than or equal to the :broadcast_pool_size option"}
    end
  end

  @impl true
  def init({name, adapter_name, pool_size, broadcast_pool_size}) do
    listener_groups = groups(adapter_name, pool_size)
    broadcast_groups = groups(adapter_name, broadcast_pool_size)

    :persistent_term.put(adapter_name, List.to_tuple(broadcast_groups))

    children =
      for group <- listener_groups do
        Supervisor.child_spec({Combo.PubSub.Adapters.PG.Worker, {name, group}}, id: group)
      end

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp groups(adapter_name, pool_size) do
    for number <- 1..pool_size do
      :"#{adapter_name}_#{number}"
    end
  end
end

defmodule Combo.PubSub.Adapters.PG.Worker do
  @moduledoc false
  use GenServer

  @doc false
  def start_link({name, group}) do
    GenServer.start_link(__MODULE__, {name, group}, name: group)
  end

  @impl true
  def init({name, group}) do
    :ok = pg_join(group)
    {:ok, name}
  end

  @impl true
  def handle_info({:forward_to_local, topic, message}, pubsub) do
    Registry.dispatch(pubsub, topic, {Combo.PubSub.Dispatcher, :dispatch, [:none, message]})
    {:noreply, pubsub}
  end

  @impl true
  def handle_info(_, pubsub) do
    {:noreply, pubsub}
  end

  defp pg_join(group) do
    :ok = :pg.join(Combo.PubSub, group, self())
  end
end
