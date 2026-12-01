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
  points carry their SRID, and vectors carry their coordinate dtype. On input,
  Relate re-resolves named-zone wall times. See `Relatex.query/3` when rebinding
  a datetime in a daylight-saving overlap.

  `bookmark` identifies an auto-commit write. For an explicit batch, the
  bookmark is returned by `Relatex.transaction/2`. `stats` holds the engine's
  mutation counters, `notifications` its list of warnings, and `plan` its
  structured EXPLAIN or PROFILE plan. Engine-supplied keys remain strings.
  The four timing fields are engine wall-clock milliseconds. When an older
  remote owner supplies only rows, columns, namespace and query type, the
  additional fields are `nil`.
  """

  @enforce_keys [:columns, :rows, :namespace, :query_type]
  defstruct @enforce_keys ++
              [
                :bookmark,
                :stats,
                :notifications,
                :plan,
                :elapsed_ms,
                :parse_ms,
                :plan_ms,
                :execute_ms
              ]

  @type t :: %__MODULE__{
          columns: [String.t()],
          rows: [[term()]],
          namespace: String.t(),
          query_type: String.t(),
          bookmark: String.t() | nil,
          stats: %{String.t() => non_neg_integer()} | nil,
          notifications: [map()] | nil,
          plan: map() | nil,
          elapsed_ms: float() | nil,
          parse_ms: float() | nil,
          plan_ms: float() | nil,
          execute_ms: float() | nil
        }

  @doc false
  def from_native(fields) do
    with {:ok, stats} when is_map(stats) <- JSON.decode(fields.stats),
         {:ok, notes} when is_list(notes) <- JSON.decode(fields.notifications),
         {:ok, plan} <- decode_plan(fields.plan) do
      {:ok, struct!(__MODULE__, %{fields | stats: stats, notifications: notes, plan: plan})}
    else
      _ -> {:error, Relatex.Error.from_native({:decode, "invalid statement metadata"})}
    end
  end

  defp decode_plan(nil), do: {:ok, nil}

  defp decode_plan(json) do
    case JSON.decode(json) do
      {:ok, plan} when is_map(plan) -> {:ok, plan}
      _ -> :error
    end
  end
end
