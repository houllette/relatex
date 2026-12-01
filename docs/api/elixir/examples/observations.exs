defmodule Relatex.Examples.Observations do
  def run do
    path = Path.join(System.tmp_dir!(), "relatex-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(path)
    date = {:date, %{year: 2026, month: 12, day: 1}}

    try do
      with_store([database: path, max_in_flight: 8], fn writer ->
        {:ok, [_, observed], "relate:" <> _sequence} =
          Relatex.transaction(writer, [
            {"CREATE (:ToolCall {id: $id})", %{"id" => "read-1"}},
            {"""
             MATCH (t:ToolCall {id: $id})
             CREATE (t)-[:OBSERVED]->(:Observation {note: $note, day: $day})
             """, %{"id" => "read-1", "note" => "sample recorded", "day" => date}}
          ])

        %{"nodes_created" => 1, "relationships_created" => 1} = observed.stats
        :ok = Relatex.checkpoint(writer)
        {:ok, %{max_in_flight: 8, in_flight: 0}} = Relatex.admission_stats(writer)

        with_store([database: path, read_only: true, namespace: "neo4j"], fn reader ->
          :ok = Relatex.set_statement_timeout(reader, 2_000)

          {:ok, %{rows: [["sample recorded", ^date]], bookmark: nil}} =
            Relatex.query(
              reader,
              """
              MATCH (:ToolCall {id: $id})-[:OBSERVED]->(o:Observation)
              RETURN o.note, o.day
              """,
              %{"id" => "read-1"}
            )

          :ok = Relatex.set_namespace(reader, "system")
          {:ok, %{namespace: "system"}} = Relatex.query(reader, "SHOW DATABASES")
          IO.puts("Read-only snapshot returned the dated observation for tool call read-1.")
        end)
      end)
    after
      File.rm_rf!(path)
    end
  end

  defp with_store(opts, fun) do
    {:ok, db} = Relatex.start_link(opts)

    try do
      fun.(db)
    after
      :ok = Relatex.stop(db)
    end
  end
end

Relatex.Examples.Observations.run()
