defmodule Combo.PubSub.Dispatcher do
  @moduledoc false

  def dispatch(pubsub, from, topic, message) do
    Registry.dispatch(pubsub, topic, {__MODULE__, :dispatch_entries, [from, message]})
    :ok
  end

  def dispatch_entries(entries, :none, message) do
    states =
      for {pid, metadata} <- entries, reduce: %{} do
        acc ->
          dispatch_with_optional_sender(pid, metadata, message, acc)
      end

    Enum.each(states, &finalize_sender/1)
  end

  def dispatch_entries(entries, from, message) do
    states =
      for {pid, metadata} <- entries, pid != from, reduce: %{} do
        acc ->
          dispatch_with_optional_sender(pid, metadata, message, acc)
      end

    Enum.each(states, &finalize_sender/1)
  end

  defp dispatch_with_optional_sender(pid, {module, meta}, message, acc) when is_atom(module) do
    state = Map.get(acc, module, nil)
    new_state = module.send(pid, meta, message, state)
    Map.put(acc, module, new_state)
  end

  defp dispatch_with_optional_sender(pid, _metadata, message, acc) do
    send(pid, message)
    acc
  end

  defp finalize_sender({module, state}) do
    if function_exported?(module, :finalize, 1), do: module.finalize(state)
  end
end
