defmodule Octri.Fixtures do
  @moduledoc "Structs the tests put in a context. Compiled first, so their protocols are too."

  defmodule Card do
    @moduledoc false
    defstruct [:holder, :card_number]
  end

  defmodule Hidden do
    @moduledoc false
    @derive {Inspect, except: [:pin]}
    defstruct [:id, :pin]
  end

  defmodule Account do
    @moduledoc false
    use Ecto.Schema
    alias __MODULE__

    schema "accounts" do
      field(:name, :string)
      field(:pin, :string, redact: true)
      field(:password, :string)
      belongs_to(:owner, Account)
    end
  end
end
