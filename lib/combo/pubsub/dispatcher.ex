defmodule Combo.PubSub.Dispatcher do
  @moduledoc false

  alias Combo.PubSub.Delivery

  def dispatch(pubsub, from, topic, message) do
    Registry.dispatch(pubsub, topic, {__MODULE__, :dispatch_entries, [from, message]})
    :ok
  end

  def dispatch_entries(entries, :none, message) do
    states =
      for entry <- entries, reduce: %{} do
        acc -> Delivery.deliver_entry(entry, message, acc)
      end

    Delivery.finalize_all(states)
  end

  def dispatch_entries(entries, from, message) do
    states =
      for {pid, _} = entry <- entries, pid != from, reduce: %{} do
        acc -> Delivery.deliver_entry(entry, message, acc)
      end

    Delivery.finalize_all(states)
  end
end
