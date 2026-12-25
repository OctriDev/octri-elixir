defmodule Octri.Application do
  @moduledoc false

  use Application

  @impl Application
  def start(_type, _args) do
    Octri.Delivery.setup()
    Octri.Source.setup()

    # Configured in `config/runtime.exs`: nothing else to call. Without a URL the
    # package stays idle until `Octri.init/1`.
    config = Application.get_all_env(:octri)
    if config[:url], do: Octri.init(config)

    Supervisor.start_link([Octri.Delivery], strategy: :one_for_one, name: Octri.Supervisor)
  end
end
