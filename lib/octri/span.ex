defmodule Octri.Span do
  @moduledoc """
  A span that has been started and not finished yet. See `Octri.start_span/2`.
  """

  @enforce_keys [:name]
  defstruct [:name, :op, :parent, :span_id, :start_time]

  @type t :: %__MODULE__{
          name: String.t(),
          op: String.t() | nil,
          parent: Octri.span_context() | nil,
          span_id: String.t() | nil,
          start_time: DateTime.t() | nil
        }
end
