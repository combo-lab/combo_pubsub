defmodule Combo.PubSub.RemoteDelivery do
  @moduledoc false
  @behaviour Combo.PubSub.Delivery

  @impl true
  def deliver(pid, meta, message, state) do
    Kernel.send(pid, {:sent, node(), meta, message, state})
    state
  end
end
