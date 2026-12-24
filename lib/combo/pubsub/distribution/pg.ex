defmodule Combo.PubSub.Distribution.PG do
  @moduledoc """
  Distributes PubSub messages across connected nodes using Distributed
  Erlang and Erlang's `:pg`.

  This is the default distribution module for `Combo.PubSub`.

  ## Configuration

  Configure the distribution through the `:distribution` option when
  starting a PubSub server:

      {Combo.PubSub,
       name: :my_pubsub,
       distribution: {Combo.PubSub.Distribution.PG, pool_size: 4}}

  The following options are supported:

    * `:pool_size` - The number of workers started on each node.
      Each worker joins a distinct process group. Defaults to `1`.

    * `:broadcast_pool_size` - The number of process groups eligible
      for outgoing broadcasts. Defaults to the value of `:pool_size`.

  Both options must be positive integers, and `:broadcast_pool_size`
  must not exceed `:pool_size`.

  Configure the same `:pool_size` on all nodes, except when changing
  the pool size in a running cluster. Avoid deriving it from
  `System.schedulers_online/0`, as nodes may have different numbers
  of schedulers.

  ## How it works

  Each PubSub server maintains its own `:pg` scope and a pool of workers
  on each node. Workers with the same index across nodes join the same
  process group.

  For example, a cluster of three nodes with `pool_size: 3` has the
  following layout:

  | Process group | Node A   | Node B   | Node C   |
  |---------------|----------|----------|----------|
  | 1             | Worker 1 | Worker 1 | Worker 1 |
  | 2             | Worker 2 | Worker 2 | Worker 2 |
  | 3             | Worker 3 | Worker 3 | Worker 3 |

  For each broadcast, the caller hashes its PID to select a single group
  from `1` through `:broadcast_pool_size`. As long as `:broadcast_pool_size`
  remains unchanged, broadcasts from the same process select the same group.

  The caller forwards the message directly to the workers in the selected
  group on remote nodes. Each worker then dispatches the message to local
  subscribers.

  The following diagram illustrates a broadcast from Node A that selects
  group 2:

  ```mermaid
  flowchart LR
      subgraph A["Node A"]
          P[Publisher]
          A1[Worker 1]
          A2[Worker 2]
          A3[Worker 3]
          SA[Local subscribers]
      end

      subgraph B["Node B"]
          B1[Worker 1]
          B2[Worker 2]
          B3[Worker 3]
          SB[Local subscribers]
      end

      subgraph C["Node C"]
          C1[Worker 1]
          C2[Worker 2]
          C3[Worker 3]
          SC[Local subscribers]
      end

      P --> SA
      P --> B2
      P --> C2
      B2 --> SB
      C2 --> SC
  ```

  On the originating node, the caller dispatches the message directly to
  local subscribers without going through a worker.

  Direct broadcasts use the same group selection mechanism but forward
  the message only to the worker on the specified node, which may be
  the current node.

  A larger pool allows workers to process incoming broadcasts from
  different publishers concurrently.

  ## Delivery semantics

  Message delivery is best-effort and relies on the caller's current view
  of process group membership.

  A return value of `:ok` does not guarantee that a message was received.
  Messages may be lost during node disconnections, worker restarts, or
  membership synchronization.

  If the target node has no known worker in the selected group, a direct
  broadcast returns `:ok` without forwarding the message.

  ## Changing the pool size

  > #### Losting messages during rolling deployments {: .warning}
  >
  > A staged rollout prevents message loss caused by incompatible pool sizes.
  > But, messages can still be lost while nodes restart, network connections
  > are interrupted, or group membership converges, etc.

  During a rolling deployment, nodes may temporarily run with different
  pool sizes. If a publisher selects a group that a remote node has not
  joined, that node will miss the broadcast.

  Use `:broadcast_pool_size` to restrict group selection independently
  of the number of workers available to receive messages. The following
  rule must hold throughout the deployment:

  > Every node must have a worker in every process group that any node
  > can select for broadcasting.

  ### Increasing the pool size

  Start the additional workers on all nodes before allowing publishers
  to select the new groups.

  For example, to increase the pool size from `1` to `2`:

  | Stage          | `:pool_size` | `:broadcast_pool_size` |
  |----------------|--------------|------------------------|
  | Initial        | 1            | 1                      |
  | First rollout  | 2            | 1                      |
  | Second rollout | 2            | 2                      |

  1. Deploy the new pool size while keeping broadcasts on the existing
     groups:

         {Combo.PubSub,
          name: :my_pubsub,
          distribution: {Combo.PubSub.Distribution.PG, pool_size: 2, broadcast_pool_size: 1}}

  2. Once all nodes have joined the new groups and membership has
     converged, remove `:broadcast_pool_size` to allow broadcasts to
     use the entire pool:

         {Combo.PubSub,
          name: :my_pubsub,
          distribution: {Combo.PubSub.Distribution.PG, pool_size: 2}}

  ### Decreasing the pool size

  Restrict broadcasts to the remaining groups on all nodes before
  removing workers.

  For example, to decrease the pool size from `2` to `1`:

  | Stage          | `:pool_size` | `:broadcast_pool_size` |
  |----------------|--------------|------------------------|
  | Initial        | 2            | 2                      |
  | First rollout  | 2            | 1                      |
  | Second rollout | 1            | 1                      |

  1. Restrict broadcasts to the new pool size while keeping all
     existing workers:

         {Combo.PubSub,
          name: :my_pubsub,
          distribution: {Combo.PubSub.Distribution.PG, pool_size: 2, broadcast_pool_size: 1}}

  2. Once all nodes are broadcasting only to the remaining groups,
     reduce `:pool_size` and remove `:broadcast_pool_size`:

         {Combo.PubSub,
          name: :my_pubsub,
          distribution: {Combo.PubSub.Distribution.PG, pool_size: 1}}

  """

  @behaviour Combo.PubSub.Distribution
  use Supervisor
  alias __MODULE__.Scope
  alias __MODULE__.Worker
  alias __MODULE__.WorkerSupervisor

  @type option :: {:pool_size, pos_integer()} | {:broadcast_pool_size, pos_integer()}

  ## Distribution callbacks

  @impl true
  def ref(opts) do
    pubsub = Keyword.fetch!(opts, :pubsub)
    distribution_name = distribution_name(pubsub)
    {_, broadcast_pool_size} = pool_sizes(opts)
    {distribution_name, broadcast_pool_size}
  end

  @impl true
  def node_name(_), do: node()

  @impl true
  def broadcast({distribution_name, broadcast_pool_size}, topic, message) do
    group = select_broadcast_group(broadcast_pool_size)
    pids = Scope.members(distribution_name, group)

    for pid <- pids, node(pid) != node() do
      Worker.forward(pid, topic, message)
    end

    :ok
  end

  @impl true
  def direct_broadcast({distribution_name, broadcast_pool_size}, node, topic, message) do
    group = select_broadcast_group(broadcast_pool_size)
    pids = Scope.members(distribution_name, group)

    case Enum.find(pids, &(node(&1) == node)) do
      nil -> :ok
      pid -> Worker.forward(pid, topic, message)
    end
  end

  defp select_broadcast_group(broadcast_pool_size) do
    :erlang.phash2(self(), broadcast_pool_size) + 1
  end

  ## Supervisor callbacks

  @doc false
  def start_link(opts) do
    opts = Keyword.validate!(opts, [:pubsub, :pool_size, :broadcast_pool_size])
    pubsub = Keyword.fetch!(opts, :pubsub)
    distribution_name = distribution_name(pubsub)
    {pool_size, broadcast_pool_size} = pool_sizes(opts)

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
          {pubsub, distribution_name, pool_size},
          name: Module.concat(distribution_name, "Supervisor")
        )
    end
  end

  @impl true
  def init({pubsub, distribution_name, pool_size}) do
    children = [
      {Scope, distribution_name},
      {WorkerSupervisor, {pubsub, distribution_name, pool_size}}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp distribution_name(pubsub) do
    Module.concat(pubsub, "Distribution")
  end

  defp pool_sizes(opts) do
    pool_size = Keyword.get(opts, :pool_size, 1)
    broadcast_pool_size = Keyword.get(opts, :broadcast_pool_size, pool_size)
    {pool_size, broadcast_pool_size}
  end
end

defmodule Combo.PubSub.Distribution.PG.WorkerSupervisor do
  @moduledoc false
  use Supervisor

  alias Combo.PubSub.Distribution.PG.Worker

  def start_link(args) do
    Supervisor.start_link(__MODULE__, args)
  end

  @impl true
  def init({pubsub, distribution_name, pool_size}) do
    children =
      for group <- 1..pool_size do
        Supervisor.child_spec({Worker, {pubsub, distribution_name, group}}, id: {:worker, group})
      end

    Supervisor.init(children, strategy: :one_for_one)
  end
end

defmodule Combo.PubSub.Distribution.PG.Worker do
  @moduledoc false
  use GenServer

  alias Combo.PubSub.Dispatcher
  alias Combo.PubSub.Distribution.PG.Scope

  def start_link(args) do
    GenServer.start_link(__MODULE__, args)
  end

  def forward(pid, topic, message) do
    send(pid, {:forward, topic, message})
    :ok
  end

  @impl true
  def init({pubsub, distribution_name, group}) do
    :ok = Scope.join(distribution_name, group)
    {:ok, pubsub}
  end

  @impl true
  def handle_info({:forward, topic, message}, pubsub) do
    Dispatcher.dispatch(pubsub, :none, topic, message)
    {:noreply, pubsub}
  end

  @impl true
  def handle_info(_, pubsub) do
    {:noreply, pubsub}
  end
end
