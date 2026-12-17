defmodule Combo.PubSub.Supervisor do
  @moduledoc false
  use Supervisor

  def start_link(opts) do
    name =
      opts[:name] ||
        raise ArgumentError, "the :name option is required when starting Combo.PubSub"

    sup_name = Module.concat(name, "Supervisor")
    Supervisor.start_link(__MODULE__, opts, name: sup_name)
  end

  @impl true
  def init(opts) do
    name = opts[:name]
    adapter = opts[:adapter] || Combo.PubSub.Adapters.PG
    adapter_name = Module.concat(name, "Adapter")
    {registry, opts} = Keyword.pop(opts, :registry, [])
    adapter_opts = Keyword.put(opts, :adapter_name, adapter_name)

    registry = Keyword.validate!(registry, [:partitions, :group_by])
    partitions = Keyword.get_lazy(registry, :partitions, &registry_default_partitions/0)
    keys = registry_keys(Keyword.get(registry, :group_by, :pid))

    registry_opts = [
      name: name,
      meta: [adapter: {adapter, adapter_name}],
      partitions: partitions,
      keys: keys
    ]

    children = [
      {Registry, registry_opts},
      {adapter, adapter_opts}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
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
