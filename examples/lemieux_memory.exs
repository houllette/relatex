# Run with `elixir examples/lemieux_memory.exs`. Start Ollama with a
# tool-capable model first, e.g. `ollama pull qwen3.8:27b`. Override that tag
# with RELATEX_OLLAMA_MODEL. Lemieux is a dependency of this example only.
Mix.install(
  [{:lemieux, "== 1.2.2"}, {:relatex, path: Path.expand("..", __DIR__)}],
  config: [req_llm: [load_dotenv: false, warn_unverified_models: false]]
)

defmodule RelatexExample.Recall do
  @behaviour Lemieux.Tool.Configured
  defstruct [:db]

  @impl true
  def name(_tool), do: "recall_observation"

  @impl true
  def read_only?(_tool), do: true

  @impl true
  def description(_tool), do: "Read the evidence a previous session captured from a tool call."

  @impl true
  def schema(_tool) do
    %{
      "type" => "object",
      "properties" => %{"session_id" => %{"type" => "string"}},
      "required" => ["session_id"]
    }
  end

  @impl true
  def run(%{db: db}, %{"session_id" => id}, _context) do
    statement = """
    MATCH (:AgentRun {id: $id})-[:CALLED]->(t:ToolCall)-[:OBSERVED]->(o:Observation)
    RETURN t.id, t.name, t.path, o.evidence
    """

    case Relatex.query(db, statement, %{"id" => id}) do
      {:ok, %{rows: [[call_id, name, path, evidence]]}} ->
        {:ok, JSON.encode!(%{call_id: call_id, name: name, path: path, evidence: evidence})}

      {:ok, %{rows: []}} ->
        {:error, "Unknown session"}

      {:ok, _result} ->
        {:error, "Expected one observation for this session"}

      {:error, error} ->
        {:error, Exception.message(error)}
    end
  end
end

defmodule RelatexExample.Memory do
  alias RelatexExample.Recall

  def run do
    directory_id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = Path.join(System.tmp_dir!(), "relatex-agent-" <> directory_id)
    File.mkdir!(root)
    {:ok, runtime} = Lemieux.Supervisor.start_link(name: __MODULE__.Agents)

    try do
      run_sessions(root)
    after
      Supervisor.stop(runtime)
      File.rm_rf!(root)
    end
  end

  defp run_sessions(root) do
    token = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    fixture = Path.join(root, "observation.txt")
    graph = Path.join(root, "graph")
    File.write!(fixture, "specimen=#{token}\n")

    first = ask(root, [Lemieux.Tools.Read], "Use read on observation.txt. Report the specimen.")
    read = successful_tool!(first, "read")
    %{"path" => source_path} = read["arguments"]

    if Path.expand(source_path, root) != fixture, do: raise("The agent read a different file")

    unless String.contains?(read["output"], "specimen=" <> token),
      do: raise("The read tool did not return the generated specimen")

    :ok = File.rm!(fixture)

    # Persist the actual tool result and its provenance, even though the
    # model's final answer may only contain a paraphrase of the observation.
    with_database(graph, [], fn db ->
      {:ok, session} = Relatex.connect(db, max_in_flight: 1)

      params = %{
        "session" => first.session_id,
        "call" => read["call_id"],
        "name" => read["name"],
        "path" => source_path,
        "evidence" => read["output"]
      }

      {:ok, :recorded, "relate:" <> _} =
        Relatex.transaction(session, fn tx ->
          {:ok, %{rows: [[count]]}} =
            Relatex.query(tx, "MATCH (c:ToolCall {id: $call}) RETURN count(c)", params)

          if count > 0, do: Relatex.rollback(tx, :duplicate_call)

          {:ok, %{stats: %{"nodes_created" => 3}}} =
            Relatex.query(
              tx,
              """
              CREATE (:AgentRun {id: $session})-[:CALLED]->
                (:ToolCall {id: $call, name: $name, path: $path})-[:OBSERVED]->
                (:Observation {evidence: $evidence})
              """,
              params
            )

          :recorded
        end)

      :ok = Relatex.stop(session)
      :ok = Relatex.checkpoint(db)
    end)

    # The first transcript and fixture are gone. This fresh agent only has
    # the lookup tool on the reopened graph and the first session's id.
    second =
      with_database(graph, [read_only: true], fn db ->
        ask(root, [%Recall{db: db}], """
        Call recall_observation for session #{first.session_id}.
        Report the specimen value from the returned evidence.
        """)
      end)

    lookup = successful_tool!(second, "recall_observation")
    retrieved = JSON.decode!(lookup["output"])

    expected = %{
      "call_id" => read["call_id"],
      "name" => "read",
      "path" => source_path,
      "evidence" => read["output"]
    }

    if retrieved != expected, do: raise("The reopened graph returned different tool evidence")

    unless second.session_id != first.session_id and String.contains?(second.text, token),
      do: raise("The fresh agent did not report the persisted specimen")

    IO.puts("Recorded read #{read["call_id"]} from Lemieux session #{first.session_id}")
    IO.puts("Recalled #{token} via #{lookup["call_id"]} in fresh session #{second.session_id}")
  end

  defp with_database(path, opts, fun) do
    {:ok, db} = Relatex.start_link([database: path] ++ opts)

    try do
      fun.(db)
    after
      :ok = Relatex.stop(db)
    end
  end

  defp ask(cwd, tools, prompt) do
    {:ok, transcript} = Lemieux.Store.Memory.new()

    try do
      {:ok, %{stop_reason: :stop, error: nil} = result} =
        Lemieux.run(prompt,
          supervisor: __MODULE__.Agents,
          provider: Lemieux.Providers.ReqLLM.new(),
          model: "ollama:" <> System.get_env("RELATEX_OLLAMA_MODEL", "qwen3.8:27b"),
          cwd: cwd,
          tools: tools,
          store: transcript,
          max_requests: 3,
          max_turns: 3,
          timeout: 90_000,
          run_deadline_ms: 120_000
        )

      result
    after
      :ok = Lemieux.Store.Memory.close(transcript)
    end
  end

  defp successful_tool!(run, name) do
    Enum.find_value(run.entries, fn
      %{type: :tool_result, payload: %{"name" => ^name, "error" => false} = payload} -> payload
      _entry -> nil
    end) || raise("Session #{run.session_id} did not complete the #{name} tool call")
  end
end

RelatexExample.Memory.run()
