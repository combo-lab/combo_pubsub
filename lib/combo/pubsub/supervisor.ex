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
    opts = Keyword.validate!(opts, [:name, registry: [], adapter: Combo.PubSub.Adapters.PG])

    pubsub = opts[:name]

    {adapter, adapter_opts} = normalize_adapter(opts[:adapter])
    adapter_name = Module.concat(pubsub, "Adapter")
    adapter_opts = Keyword.merge(adapter_opts, name: adapter_name, pubsub: pubsub)

    registry_opts = registry_options(pubsub, {adapter, adapter_name}, opts[:registry])

    children = [
      {Registry, registry_opts},
      {adapter, adapter_opts}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp normalize_adapter(module) when is_atom(module) do
    {module, []}
  end

  defp normalize_adapter({module, opts}) when is_atom(module) and is_list(opts) do
    {module, opts}
  end

  defp registry_options(pubsub, adapter, opts) do
    opts = Keyword.validate!(opts, [:partitions, :group_by])

    [
      name: pubsub,
      meta: [adapter: adapter],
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
