defmodule SymphonyElixir.Agent do
  @moduledoc """
  Behaviour for coding-agent backends that Symphony can drive against a tracker
  issue inside an isolated workspace.

  Each backend exposes the same session lifecycle that `AgentRunner` relies on:
  start a session bound to a workspace, run one or more turns, then stop it. The
  turn callback emits normalized `on_message` events (`:session_started`,
  `:turn_completed`, `:turn_failed`, token usage, ...) so the orchestrator and
  dashboard stay agent-agnostic.
  """

  alias SymphonyElixir.Config

  @type session :: term()

  @callback start_session(workspace :: Path.t(), opts :: keyword()) ::
              {:ok, session()} | {:error, term()}
  @callback run_turn(session :: session(), prompt :: String.t(), issue :: map(), opts :: keyword()) ::
              {:ok, map()} | {:error, term()}
  @callback stop_session(session :: session()) :: :ok

  @doc """
  Resolves the configured agent backend module.

  Honors the `--agent` CLI override first, then `agent.kind` from `WORKFLOW.md`,
  defaulting to Codex.
  """
  @spec resolve() :: module()
  def resolve do
    case Config.agent_kind() do
      "claude_code" -> SymphonyElixir.Agent.ClaudeCode
      _ -> SymphonyElixir.Agent.Codex
    end
  end
end
