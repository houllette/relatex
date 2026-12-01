defmodule Relatex.Result do
  @moduledoc """
  An ordered list of column names and rows from one Cypher statement.

  Each row follows the column order. `namespace` is the resolved graph name.
  `query_type` is the engine's classification (`"r"`, `"w"`, `"rw"`, or `"s"`).

  Null, boolean, integer, string, list, and map cells use the corresponding
  Elixir values (Cypher null is `nil`). Map keys and identifiers remain binaries.
  Finite floats use Elixir floats. Non-finite floats use
  `{:float, :nan | :infinity | :negative_infinity}`.

  Graph entities use `{:node, fields}`, `{:relationship, fields}`, and
  `{:path, %{elements: elements}}`. Node fields include `:id`, `:element_id`,
  `:labels`, and `:properties`. Relationships include their type, properties,
  identity, and start/end IDs. Paths preserve traversal order.

  Dates, local/zoned times and datetimes, durations, points and vectors use
  tagged tuples with component maps. Temporal components preserve nanoseconds,
  points carry their SRID, and vectors carry their coordinate dtype.
  """

  @enforce_keys [:columns, :rows, :namespace, :query_type]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          columns: [String.t()],
          rows: [[term()]],
          namespace: String.t(),
          query_type: String.t()
        }
end
