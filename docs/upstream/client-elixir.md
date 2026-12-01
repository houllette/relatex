# Embed Relate in Elixir

## Install

Add `{:relatex, "~> 0.2.0"}` to your Mix dependencies and run `mix deps.get`. Mix compiles a NIF against the pinned Relate C archive. To exercise the current engine checkout, stage its static library and header under `RELATEX_FFI_DIR`.

## Minimal usage

```elixir
{:ok, db} = Relatex.start_link(database: ":memory:")
{:ok, %{rows: [[42]]}} = Relatex.query(db, "RETURN $n", %{"n" => 42})
:ok = Relatex.stop(db)
```

## Gotchas

Use a directory for durable agent memory. One owner serializes statements on one connection. Set `:max_in_flight` on the owner to bound admitted queries and batches. A `"Relatex.Overloaded"` admission error is safe to retry because execution never began. Use `transaction/2` for an atomic batch, and the engine's `:statement_timeout` to bound query execution. Match `{:error, error}` and inspect `error.code` or `error.retryable`. A decode error after a successful auto-commit statement can accompany a durable write. User-supplied property names and parameter keys are binaries.

## Contract

The API spec defines result shapes, value tags and lifecycle. The example verifies a committed observation after closing and reopening the store. [Elixir spec](../api/elixir/spec.md) · [Runnable example](../api/elixir/examples/observations.exs)
