# Embed Relate in Elixir

## Install

Add `{:relatex, "~> 0.3.0"}` to your Mix dependencies and run `mix deps.get`. Mix compiles a NIF against the pinned Relate C archive. To exercise the current engine checkout, stage its static library and header under `RELATEX_FFI_DIR`.

## Minimal usage

```elixir
{:ok, db} = Relatex.start_link(database: ":memory:")
{:ok, %{rows: [[42]]}} = Relatex.query(db, "RETURN $n", %{"n" => 42})
:ok = Relatex.stop(db)
```

## Gotchas

Use a directory for durable agent memory. The database owner provides a default connection. Use `Relatex.connect(db, opts)` for further live sessions on the same graph. Each session serializes its own statements. Set `:max_in_flight` on the owner to bound admitted operations. A `"Relatex.Overloaded"` admission error is safe to retry because execution never began. Use `transaction/2` for an atomic batch or pass a one-argument callback to choose the next query in Elixir within the same transaction. Query using the supplied transaction handle and call `Relatex.rollback(tx, reason)` for a deliberate rollback. Use the engine's `:statement_timeout` to bound query execution. Match `{:error, error}` and inspect `error.code` or `error.retryable`. A decode error after a successful auto-commit statement can accompany a durable write. A directory owner with `read_only: true` can open alongside a live writer. Reopen to advance its snapshot. `checkpoint/1` waits for the engine checkpoint and `admission_stats/1` reports occupied slots and cumulative refusals. Namespace and timeout changes apply to the owner's whole connection. Statement results include mutation counters, execution timings, plans, notifications, and auto-commit bookmarks. Temporal, duration, point and vector cells accept tagged parameters. Relate re-resolves named-zone wall times. For an exact daylight-saving overlap, bind explicit-offset and region text to `datetime($text)`. User-supplied property names and parameter keys are binaries.

## Contract

The API spec defines result shapes, value tags and lifecycle. The example verifies a committed observation after closing and reopening the store. [Elixir spec](../api/elixir/spec.md) · [Runnable example](../api/elixir/examples/observations.exs)
