defmodule Combo.PubSub.Adapters.PG do
  @moduledoc """
  The adapter based on `:pg`.

  It uses Distributed Erlang and `:pg` to propagate messages between connected
  nodes.

  Its `:pool_size` option controls the number of adapter workers per node
  and defaults to `1`. The `:broadcast_pool_size` option sets the number of
  groups used for broadcasting and defaults to `:pool_size`. Both sizes must
  be positive integers, and `:broadcast_pool_size` must not exceed `:pool_size`.

  Configure the same `:pool_size` on all nodes, except during the staged migration
  described below. Avoid deriving it from `System.schedulers_online/0`, since
  nodes may have different numbers of schedulers.

  ## Safe migration for pool size

  When you need to change the pool size in a running cluster, you can use the
  `:broadcast_pool_size` option to ensure no messages are lost during the
  migration.

  ### Increasing the pool size

  Let's say we want to increase the pool size from `1` to `2` for two nodes.

  1. All nodes running with `pool_size: 1`:
  ```elixir
  {Combo.PubSub, name: :my_pubsub, adapter: {Combo.PubSub.Adapters.PG, pool_size: 1}}
  ```

  ```mermaid
  graph TD
      subgraph "Initial State"
          subgraph "Node 1"
              A1[Worker 1<br/>Broadcast & Receive]
          end
          subgraph "Node 2"
              B1[Worker 1<br/>Broadcast & Receive]
          end
          A1 <--> B1
      end
  ```

  2. All nodes running with new pool size but keep broadcasting on the old size:
  ```elixir
  {Combo.PubSub, name: :my_pubsub,
   adapter: {Combo.PubSub.Adapters.PG, pool_size: 2, broadcast_pool_size: 1}}
  ```

  ```mermaid
  graph TD
      subgraph "Deploy Node1"
          subgraph "Node 1"
              A1[Worker 1<br/>Broadcast & Receive]
              A2[Worker 2<br/>Receive]
          end
          subgraph "Node 2"
              B1[Worker 1<br/>Broadcast & Receive]
          end
          A1 <--> B1
      end
  ```

  ```mermaid
  graph TD
      subgraph "Deploy Node2"
          subgraph "Node 1"
              A1[Worker 1<br/>Broadcast & Receive]
              A2[Worker 2<br/>Receive]
          end
          subgraph "Node 2"
              B1[Worker 1<br/>Broadcast & Receive]
              B2[Worker 2<br/>Receive]
          end
          A1 <--> B1
      end
  ```

  3. All nodes running with new pool size:
  ```elixir
  {Combo.PubSub, name: :my_pubsub, adapter: {Combo.PubSub.Adapters.PG, pool_size: 2}}
  ```

  ```mermaid
  graph TD
      subgraph "Deploy Node 1"
          subgraph "Node 1"
              A1[Worker 1<br/>Broadcast & Receive]
              A2[Worker 2<br/>Broadcast & Receive]
          end
          subgraph "Node 2"
              B1[Worker 1<br/>Broadcast & Receive]
              B2[Worker 2<br/>Receive]
          end
          A1 <--> B1
          A2  --> B2
      end
  ```

  ```mermaid
  graph TD
      subgraph "Deploy Node 2"
          subgraph "Node 1"
              A1[Worker 1<br/>Broadcast & Receive]
              A2[Worker 2<br/>Broadcast & Receive]
          end
          subgraph "Node 2"
              B1[Worker 1<br/>Broadcast & Receive]
              B2[Worker 2<br/>Broadcast & Receive]
          end
          A1 <--> B1
          A2 <--> B2
      end
  ```

  ### Decreasing the pool size

  Let's say we want to decrease the pool size from `2` to `1` for two nodes.

  1. All nodes running with `pool_size: 2`:
  ```elixir
  {Combo.PubSub, name: :my_pubsub, adapter: {Combo.PubSub.Adapters.PG, pool_size: 2}}
  ```

  ```mermaid
  graph TD
      subgraph "Initial State"
          subgraph "Node 1"
              A1[Worker 1<br/>Broadcast & Receive]
              A2[Worker 2<br/>Broadcast & Receive]
          end
          subgraph "Node 2"
              B1[Worker 1<br/>Broadcast & Receive]
              B2[Worker 2<br/>Broadcast & Receive]
          end
          A1 <--> B1
          A2 <--> B2
      end
  ```

  2. All nodes running with old pool size but keep broadcasting on the new size:
  ```elixir
  {Combo.PubSub, name: :my_pubsub,
   adapter: {Combo.PubSub.Adapters.PG, pool_size: 2, broadcast_pool_size: 1}}
  ```

  ```mermaid
  graph TD
      subgraph "Deploy Node 1"
          subgraph "Node 1"
              A1[Worker 1<br/>Broadcast & Receive]
              A2[Worker 2<br/>Receive]
          end
          subgraph "Node 2"
              B1[Worker 1<br/>Broadcast & Receive]
              B2[Worker 2<br/>Broadcast & Receive]
          end
          A1 <--> B1
          A2 <--- B2
      end
  ```

  ```mermaid
  graph TD
      subgraph "Deploy Node2"
          subgraph "Node 1"
              A1[Worker 1<br/>Broadcast & Receive]
              A2[Worker 2<br/>Receive]
          end
          subgraph "Node 2"
              B1[Worker 1<br/>Broadcast & Receive]
              B2[Worker 2<br/>Receive]
          end
          A1 <--> B1
      end
  ```

  3. All nodes running with new pool size:
  ```elixir
  {Combo.PubSub, name: :my_pubsub, adapter: {Combo.PubSub.Adapters.PG, pool_size: 1}}
  ```

  ```mermaid
  graph TD
      subgraph "Deploy Node 1"
          subgraph "Node 1"
              A1[Worker 1<br/>Broadcast & Receive]
               end
          subgraph "Node 2"
              B1[Worker 1<br/>Broadcast & Receive]
              B2[Worker 2<br/>Receive]
          end
          A1 <--> B1
      end
  ```

  ```mermaid
  graph TD
      subgraph "Deploy Node 2"
          subgraph "Node 1"
              A1[Worker 1<br/>Broadcast & Receive]
           end
          subgraph "Node 2"
              B1[Worker 1<br/>Broadcast & Receive]
           end
          A1 <--> B1
       end
  ```

  """

  @behaviour Combo.PubSub.Adapter
  use Supervisor
  alias __MODULE__.Worker

  @type option :: {:pool_size, pos_integer()} | {:broadcast_pool_size, pos_integer()}

  ## Adapter callbacks

  @impl true
  def node_name(_), do: node()

  @impl true
  def broadcast(adapter_name, topic, message) do
    broadcast_group = select_broadcast_group(adapter_name)
    pids = members(broadcast_group)
    message = forward_to_local(topic, message)

    for pid <- pids, node(pid) != node() do
      send(pid, message)
    end

    :ok
  end

  @impl true
  def direct_broadcast(adapter_name, node, topic, message) do
    broadcast_group = select_broadcast_group(adapter_name)
    worker = build_worker_name(broadcast_group)
    message = forward_to_local(topic, message)
    send({worker, node}, message)
    :ok
  end

  defp forward_to_local(topic, message) do
    {:forward_to_local, topic, message}
  end

  ## Supervisor callbacks

  @doc false
  def start_link(opts) do
    opts = Keyword.validate!(opts, [:name, :pubsub, :broadcast_pool_size, pool_size: 1])
    name = Keyword.fetch!(opts, :name)
    pubsub = Keyword.fetch!(opts, :pubsub)
    pool_size = opts[:pool_size]
    broadcast_pool_size = Keyword.get(opts, :broadcast_pool_size, pool_size)

    cond do
      not (is_integer(pool_size) and pool_size > 0) ->
        {:error, "the :pool_size option must be a positive integer"}

      not (is_integer(broadcast_pool_size) and broadcast_pool_size > 0) ->
        {:error, "the :broadcast_pool_size option must be a positive integer"}

      pool_size < broadcast_pool_size ->
        {:error,
         "the :pool_size option must be greater than or equal to the :broadcast_pool_size option"}

      true ->
        Supervisor.start_link(
          __MODULE__,
          {pubsub, name, pool_size, broadcast_pool_size},
          name: Module.concat(name, "Supervisor")
        )
    end
  end

  @impl true
  def init({pubsub, adapter_name, pool_size, broadcast_pool_size}) do
    listener_groups = build_group_names(adapter_name, pool_size)
    broadcast_groups = build_group_names(adapter_name, broadcast_pool_size)

    persistent_broadcast_groups(adapter_name, broadcast_groups)

    children =
      for group <- listener_groups do
        worker = build_worker_name(group)
        Supervisor.child_spec({Worker, {pubsub, group, worker}}, id: worker)
      end

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp build_group_names(adapter_name, pool_size) do
    for number <- 1..pool_size, do: build_group_name(adapter_name, number)
  end

  defp build_group_name(adapter, number), do: Module.concat(adapter, "Group#{number}")
  defp build_worker_name(group), do: Module.concat(group, "Worker")

  defp persistent_broadcast_groups(adapter_name, broadcast_groups) do
    # convert the list to a tuple for faster access
    broadcast_groups_tuple = List.to_tuple(broadcast_groups)
    :persistent_term.put(adapter_name, broadcast_groups_tuple)
  end

  defp select_broadcast_group(adapter_name) do
    broadcast_groups_tuple = :persistent_term.get(adapter_name)
    index = :erlang.phash2(self(), tuple_size(broadcast_groups_tuple))
    elem(broadcast_groups_tuple, index)
  end

  @doc false
  def join_group(group) do
    :pg.join(Combo.PubSub, group, self())
  end

  defp members(group) do
    :pg.get_members(Combo.PubSub, group)
  end
end

defmodule Combo.PubSub.Adapters.PG.Worker do
  @moduledoc false
  use GenServer

  alias Combo.PubSub.Adapters.PG
  alias Combo.PubSub.Dispatcher

  @doc false
  def start_link({pubsub, group, worker}) do
    GenServer.start_link(__MODULE__, {pubsub, group}, name: worker)
  end

  @impl true
  def init({pubsub, group}) do
    :ok = PG.join_group(group)
    {:ok, pubsub}
  end

  @impl true
  def handle_info({:forward_to_local, topic, message}, pubsub) do
    Registry.dispatch(pubsub, topic, {Dispatcher, :dispatch, [:none, message]})
    {:noreply, pubsub}
  end

  @impl true
  def handle_info(_, pubsub) do
    {:noreply, pubsub}
  end
end
