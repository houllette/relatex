defmodule Relatex.Examples.Observations do
  def run do
    path = Path.join(System.tmp_dir!(), "relatex-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(path)

    try do
      with_store(path, fn db ->
        {:ok, [_, _], "relate:" <> _sequence} =
          Relatex.transaction(db, [
            {"CREATE (:ToolCall {id: $id})", %{"id" => "read-1"}},
            {"""
             MATCH (t:ToolCall {id: $id})
             CREATE (t)-[:OBSERVED]->(:Observation {note: $note})
             """, %{"id" => "read-1", "note" => "sample recorded"}}
          ])
      end)

      with_store(path, fn db ->
        {:ok, %{columns: ["note"], rows: [["sample recorded"]]}} =
          Relatex.query(
            db,
            """
            MATCH (:ToolCall {id: $id})-[:OBSERVED]->(o:Observation)
            RETURN o.note AS note
            """,
            %{"id" => "read-1"}
          )

        IO.puts("Reopened graph returned the observation for tool call read-1.")
      end)
    after
      File.rm_rf!(path)
    end
  end

  defp with_store(path, fun) do
    {:ok, db} = Relatex.start_link(database: path, max_in_flight: 8)

    try do
      fun.(db)
    after
      :ok = Relatex.stop(db)
    end
  end
end

Relatex.Examples.Observations.run()
