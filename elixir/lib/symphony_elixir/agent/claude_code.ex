defmodule SymphonyElixir.Agent.ClaudeCode do
  @moduledoc """
  `SymphonyElixir.Agent` backend that drives the Claude Code CLI (`claude`) in
  headless streaming mode.

  A single `claude` process is launched per session with streaming JSON on both
  stdin and stdout (`--input-format stream-json --output-format stream-json`).
  Each `run_turn/4` writes one user message and consumes the event stream until
  the turn's `result` event, translating Claude events into Symphony's normalized
  `on_message` vocabulary (`:session_started`, `:turn_completed`, `:turn_failed`,
  token usage) so the orchestrator and dashboard stay agent-agnostic.

  Token usage is accumulated across turns (Claude reports per-turn usage, while
  the orchestrator expects monotonically increasing cumulative totals).
  """

  @behaviour SymphonyElixir.Agent

  require Logger

  alias SymphonyElixir.Agent.Launcher
  alias SymphonyElixir.Config

  # Atomics indices for cumulative session state shared across turns.
  @idx_input 1
  @idx_output 2
  @idx_total 3
  @idx_turn 4

  @type session :: %{
          port: port(),
          metadata: map(),
          workspace: Path.t(),
          worker_host: String.t() | nil,
          counters: :atomics.atomics_ref()
        }

  @impl true
  @spec start_session(Path.t(), keyword()) :: {:ok, session()} | {:error, term()}
  def start_session(workspace, opts \\ []) do
    worker_host = Keyword.get(opts, :worker_host)
    config = Config.settings!().claude_code

    with {:ok, expanded_workspace} <- Launcher.validate_workspace_cwd(workspace, worker_host),
         {:ok, port} <- Launcher.start_port(expanded_workspace, worker_host, build_command(config)) do
      {:ok,
       %{
         port: port,
         metadata: Launcher.port_metadata(port, worker_host),
         workspace: expanded_workspace,
         worker_host: worker_host,
         counters: :atomics.new(4, signed: false)
       }}
    end
  end

  @impl true
  @spec run_turn(session(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_turn(%{port: port, counters: counters} = session, prompt, issue, opts \\ []) do
    on_message = Keyword.get(opts, :on_message, &default_on_message/1)
    turn_number = :atomics.add_get(counters, @idx_turn, 1)

    case write_user_message(port, prompt) do
      :ok ->
        Logger.info("Claude Code turn started for #{issue_context(issue)} turn=#{turn_number}")

        await_turn(session, on_message, issue, turn_number, "", nil)

      {:error, reason} ->
        Logger.error("Claude Code turn failed to start for #{issue_context(issue)}: #{inspect(reason)}")
        emit(on_message, :startup_failed, %{reason: reason}, session.metadata)
        {:error, reason}
    end
  end

  @impl true
  @spec stop_session(session()) :: :ok
  def stop_session(%{port: port}) when is_port(port), do: Launcher.stop_port(port)
  def stop_session(_session), do: :ok

  # ── stream consumption ──────────────────────────────────────────────────

  defp await_turn(%{port: port} = session, on_message, issue, turn_number, pending_line, session_id) do
    timeout_ms = Config.settings!().claude_code.turn_timeout_ms

    receive do
      {^port, {:data, {:eol, chunk}}} ->
        line = pending_line <> to_string(chunk)
        handle_line(session, on_message, issue, turn_number, line, session_id)

      {^port, {:data, {:noeol, chunk}}} ->
        await_turn(session, on_message, issue, turn_number, pending_line <> to_string(chunk), session_id)

      {^port, {:exit_status, status}} ->
        emit(on_message, :turn_failed, %{reason: {:port_exit, status}}, session.metadata)
        {:error, {:port_exit, status}}
    after
      timeout_ms ->
        emit(on_message, :turn_failed, %{reason: :turn_timeout}, session.metadata)
        {:error, :turn_timeout}
    end
  end

  defp handle_line(session, on_message, issue, turn_number, line, session_id) do
    case Jason.decode(String.trim(line)) do
      {:ok, %{"type" => "result"} = event} ->
        finish_turn(session, on_message, issue, turn_number, event, session_id)

      {:ok, %{"type" => type} = event} ->
        {session_id, on_message} =
          maybe_emit_session_started(session, on_message, turn_number, event, session_id)

        emit_stream_event(session, on_message, type, event)
        await_turn(session, on_message, issue, turn_number, "", session_id)

      {:ok, _other} ->
        await_turn(session, on_message, issue, turn_number, "", session_id)

      {:error, _reason} ->
        log_non_json_line(line)
        await_turn(session, on_message, issue, turn_number, "", session_id)
    end
  end

  defp finish_turn(session, on_message, issue, turn_number, event, session_id) do
    {emitted_session_id, on_message} =
      maybe_emit_session_started(session, on_message, turn_number, event, session_id)

    usage = accumulate_usage(session.counters, Map.get(event, "usage"))
    metadata = Map.put(session.metadata, :usage, usage)
    composite_session_id = emitted_session_id || "claude-#{turn_number}"

    if turn_errored?(event) do
      Logger.warning("Claude Code turn failed for #{issue_context(issue)} session_id=#{composite_session_id}: #{inspect(result_subtype(event))}")

      emit(on_message, :turn_failed, %{usage: usage, payload: event, raw: Jason.encode!(event)}, metadata)
      {:error, {:turn_failed, result_subtype(event)}}
    else
      Logger.info("Claude Code turn completed for #{issue_context(issue)} session_id=#{composite_session_id}")

      emit(on_message, :turn_completed, %{usage: usage, payload: event, raw: Jason.encode!(event)}, metadata)

      {:ok,
       %{
         result: Map.get(event, "result"),
         session_id: composite_session_id,
         usage: usage
       }}
    end
  end

  # ── event helpers ───────────────────────────────────────────────────────

  defp maybe_emit_session_started(_session, on_message, _turn_number, _event, session_id)
       when is_binary(session_id) do
    {session_id, on_message}
  end

  defp maybe_emit_session_started(session, on_message, turn_number, event, nil) do
    case Map.get(event, "session_id") do
      claude_session_id when is_binary(claude_session_id) ->
        composite = "#{claude_session_id}-#{turn_number}"

        emit(
          on_message,
          :session_started,
          %{session_id: composite, thread_id: claude_session_id, turn_id: turn_number},
          session.metadata
        )

        {composite, on_message}

      _ ->
        {nil, on_message}
    end
  end

  defp emit_stream_event(session, on_message, type, event)
       when type in ["assistant", "user", "stream_event", "system"] do
    emit(on_message, :notification, %{payload: event, raw: type}, session.metadata)
  end

  defp emit_stream_event(session, on_message, _type, event) do
    emit(on_message, :other_message, %{payload: event}, session.metadata)
  end

  defp turn_errored?(event) do
    Map.get(event, "is_error") == true or
      (is_binary(result_subtype(event)) and String.starts_with?(result_subtype(event), "error"))
  end

  defp result_subtype(event), do: Map.get(event, "subtype")

  # Claude reports per-turn usage; accumulate into monotonic cumulative totals
  # so the orchestrator's delta tracking stays correct across turns.
  defp accumulate_usage(counters, usage) when is_map(usage) do
    input =
      int(Map.get(usage, "input_tokens")) +
        int(Map.get(usage, "cache_read_input_tokens")) +
        int(Map.get(usage, "cache_creation_input_tokens"))

    output = int(Map.get(usage, "output_tokens"))

    cum_input = :atomics.add_get(counters, @idx_input, input)
    cum_output = :atomics.add_get(counters, @idx_output, output)
    cum_total = :atomics.add_get(counters, @idx_total, input + output)

    %{input_tokens: cum_input, output_tokens: cum_output, total_tokens: cum_total}
  end

  defp accumulate_usage(counters, _usage) do
    %{
      input_tokens: :atomics.get(counters, @idx_input),
      output_tokens: :atomics.get(counters, @idx_output),
      total_tokens: :atomics.get(counters, @idx_total)
    }
  end

  defp int(value) when is_integer(value) and value >= 0, do: value
  defp int(_value), do: 0

  # ── command construction ────────────────────────────────────────────────

  defp build_command(config) do
    base = [
      config.command,
      "-p",
      "--input-format",
      "stream-json",
      "--output-format",
      "stream-json",
      "--verbose"
    ]

    flags =
      []
      |> append_flag("--permission-mode", config.permission_mode)
      |> append_flag("--model", config.model)
      |> append_list_flag("--allowedTools", config.allowed_tools)
      |> append_list_flag("--disallowedTools", config.disallowed_tools)
      |> append_flag("--mcp-config", config.mcp_config)

    extra = Enum.map(config.extra_args || [], &Launcher.shell_escape/1)

    (base ++ flags ++ extra) |> Enum.join(" ")
  end

  defp append_flag(args, _flag, nil), do: args
  defp append_flag(args, _flag, ""), do: args

  defp append_flag(args, flag, value) when is_binary(value) do
    args ++ [flag, Launcher.shell_escape(value)]
  end

  defp append_list_flag(args, _flag, nil), do: args
  defp append_list_flag(args, _flag, []), do: args

  defp append_list_flag(args, flag, values) when is_list(values) do
    args ++ [flag, Launcher.shell_escape(Enum.join(values, ","))]
  end

  # ── misc ────────────────────────────────────────────────────────────────

  defp write_user_message(port, prompt) do
    payload = %{"type" => "user", "message" => %{"role" => "user", "content" => prompt}}

    case Port.command(port, Jason.encode!(payload) <> "\n") do
      true -> :ok
    end
  rescue
    error -> {:error, error}
  end

  defp emit(on_message, event, details, metadata) when is_function(on_message, 1) do
    metadata
    |> Map.merge(details)
    |> Map.put(:event, event)
    |> Map.put(:timestamp, DateTime.utc_now())
    |> on_message.()
  end

  defp log_non_json_line(line) do
    text = line |> to_string() |> String.trim() |> String.slice(0, 1_000)

    if text != "" do
      if String.match?(text, ~r/\b(error|warn|warning|failed|fatal|panic|exception)\b/i) do
        Logger.warning("Claude Code output: #{text}")
      else
        Logger.debug("Claude Code output: #{text}")
      end
    end
  end

  defp default_on_message(_message), do: :ok

  defp issue_context(%{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end

  defp issue_context(_issue), do: "issue_id=n/a issue_identifier=n/a"
end
