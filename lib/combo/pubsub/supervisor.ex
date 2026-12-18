defmodule Combo.PubSub.Supervisor do
  @moduledoc false
  use Supervisor

  def start_link(opts) do
    pubsub =
      opts[:name] ||
        raise ArgumentError, "the :name option is required when starting Combo.PubSub"

    sup_name = Module.concat(pubsub, "Supervisor")
    Supervisor.start_link(__MODULE__, opts, name: sup_name)
  end

  @impl true
  def init(opts) do
    opts =
      Keyword.validate!(opts, [:name, registry: [], distribution: Combo.PubSub.Distribution.PG])

    pubsub = opts[:name]

    {distribution_module, distribution_opts} = normalize_distribution(opts[:distribution])
    distribution_name = Module.concat(pubsub, "Distribution")
    distribution_ref = {:distribution, distribution_module, distribution_name}
    distribution_opts = Keyword.merge(distribution_opts, name: distribution_name, pubsub: pubsub)

    registry_opts = registry_options(pubsub, distribution_ref, opts[:registry])

    children = [
      {Registry, registry_opts},
      {distribution_module, distribution_opts}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp normalize_distribution(distribution_module) when is_atom(distribution_module) do
    {distribution_module, []}
  end

  defp normalize_distribution({distribution_module, distribution_opts})
       when is_atom(distribution_module) and is_list(distribution_opts) do
    {distribution_module, distribution_opts}
  end

  defp registry_options(pubsub, distribution_ref, opts) do
    opts = Keyword.validate!(opts, [:partitions, :group_by])

    [
      name: pubsub,
      meta: [distribution_ref: distribution_ref],
      partitions: Keyword.get_lazy(opts, :partitions, &registry_default_partitions/0),
      keys: registry_keys(Keyword.get(opts, :group_by, :pid))
    ]
  end

  defp registry_default_partitions do
    ceil(System.schedulers_online() / 4)
  end

  defp registry_keys(:pid), do: :duplicate
  defp registry_keys(:key), do: {:duplicate, :key}

  defp registry_keys(other) do
    raise ArgumentError,
          "invalid :group_by option (got #{inspect(other)}), must be :pid or :key"
  end
end
