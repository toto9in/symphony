defmodule SymphonyElixir.Agent.Codex do
  @moduledoc """
  `SymphonyElixir.Agent` backend backed by the Codex app-server client.

  Thin wrapper over `SymphonyElixir.Codex.AppServer` so the rest of the system
  can talk to Codex through the generic agent behaviour.
  """

  @behaviour SymphonyElixir.Agent

  alias SymphonyElixir.Codex.AppServer

  @impl true
  def start_session(workspace, opts \\ []), do: AppServer.start_session(workspace, opts)

  @impl true
  def run_turn(session, prompt, issue, opts \\ []), do: AppServer.run_turn(session, prompt, issue, opts)

  @impl true
  def stop_session(session), do: AppServer.stop_session(session)
end
