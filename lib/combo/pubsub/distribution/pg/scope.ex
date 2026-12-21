defmodule Combo.PubSub.Distribution.PG.Scope do
  @moduledoc false

  def child_spec(scope) do
    %{
      id: __MODULE__,
      start: {:pg, :start_link, [scope]}
    }
  end

  def join(scope, group) do
    :pg.join(scope, group, self())
  end

  def members(scope, group) do
    :pg.get_members(scope, group)
  end
end
