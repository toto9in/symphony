defmodule SymphonyElixir.ClaudeCodeTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Agent
  alias SymphonyElixir.Agent.ClaudeCode

  describe "Agent.resolve/0" do
    test "defaults to the Codex backend" do
      write_workflow_file!(Workflow.workflow_file_path(), [])
      assert Agent.resolve() == SymphonyElixir.Agent.Codex
    end

    test "selects the Claude Code backend from agent.kind" do
      write_workflow_file!(Workflow.workflow_file_path(), agent_kind: "claude_code")
      assert Agent.resolve() == SymphonyElixir.Agent.ClaudeCode
    end

    test "CLI override takes precedence over WORKFLOW.md" do
      write_workflow_file!(Workflow.workflow_file_path(), agent_kind: "codex")
      Application.put_env(:symphony_elixir, :agent_kind_override, "claude_code")
      assert Agent.resolve() == SymphonyElixir.Agent.ClaudeCode
      assert Config.agent_kind() == "claude_code"
    end
  end

  describe "config validation" do
    test "rejects an unsupported agent kind" do
      write_workflow_file!(Workflow.workflow_file_path(), agent_kind: "gemini")
      assert {:error, {:unsupported_agent_kind, "gemini"}} = Config.validate!()
    end

    test "stall timeout follows the active agent backend" do
      write_workflow_file!(Workflow.workflow_file_path(),
        agent_kind: "claude_code",
        claude_code_command: "claude",
        claude_code_stall_timeout_ms: 12_345
      )

      assert Config.stall_timeout_ms() == 12_345
    end
  end

  describe "ClaudeCode adapter" do
    test "rejects a workspace outside the workspace root" do
      test_root = unique_tmp("claude-cwd-guard")

      try do
        workspace_root = Path.join(test_root, "workspaces")
        outside = Path.join(test_root, "outside")
        File.mkdir_p!(workspace_root)
        File.mkdir_p!(outside)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_kind: "claude_code",
          claude_code_command: "claude"
        )

        assert {:error, {:invalid_workspace_cwd, :outside_workspace_root, _path, _root}} =
                 ClaudeCode.start_session(outside)
      after
        File.rm_rf(test_root)
      end
    end

    test "maps the Claude event stream to normalized events and accumulates tokens" do
      test_root = unique_tmp("claude-stream")

      try do
        workspace_root = Path.join(test_root, "workspaces")
        workspace = Path.join(workspace_root, "MT-1")
        File.mkdir_p!(workspace)

        fake = Path.join(test_root, "fake-claude")
        write_fake_claude!(fake)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_kind: "claude_code",
          claude_code_command: fake
        )

        issue = %Issue{
          id: "issue-1",
          identifier: "MT-1",
          title: "Stream mapping",
          description: "x",
          state: "In Progress",
          url: "https://example.org/issues/MT-1",
          labels: ["backend"]
        }

        test_pid = self()
        on_message = fn message -> send(test_pid, {:claude_message, message}) end

        assert {:ok, session} = ClaudeCode.start_session(workspace)

        # Turn 1
        assert {:ok, %{session_id: "sess-1-1", usage: usage1}} =
                 ClaudeCode.run_turn(session, "first turn", issue, on_message: on_message)

        assert usage1 == %{input_tokens: 100, output_tokens: 50, total_tokens: 150}
        assert_received {:claude_message, %{event: :session_started, session_id: "sess-1-1"}}

        assert_received {:claude_message, %{event: :turn_completed, usage: %{total_tokens: 150}}}

        # Turn 2 keeps the same process and accumulates cumulative tokens.
        assert {:ok, %{session_id: "sess-1-2", usage: usage2}} =
                 ClaudeCode.run_turn(session, "second turn", issue, on_message: on_message)

        assert usage2 == %{input_tokens: 200, output_tokens: 100, total_tokens: 300}
        assert_received {:claude_message, %{event: :session_started, session_id: "sess-1-2"}}

        assert :ok = ClaudeCode.stop_session(session)
      after
        File.rm_rf(test_root)
      end
    end

    test "surfaces an error result as a turn failure" do
      test_root = unique_tmp("claude-error")

      try do
        workspace_root = Path.join(test_root, "workspaces")
        workspace = Path.join(workspace_root, "MT-2")
        File.mkdir_p!(workspace)

        fake = Path.join(test_root, "fake-claude-error")
        write_fake_claude_error!(fake)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_kind: "claude_code",
          claude_code_command: fake
        )

        issue = %Issue{
          id: "issue-2",
          identifier: "MT-2",
          title: "Error",
          description: "x",
          state: "In Progress",
          url: "https://example.org/issues/MT-2",
          labels: ["backend"]
        }

        test_pid = self()
        on_message = fn message -> send(test_pid, {:claude_message, message}) end

        assert {:ok, session} = ClaudeCode.start_session(workspace)

        assert {:error, {:turn_failed, "error_max_turns"}} =
                 ClaudeCode.run_turn(session, "go", issue, on_message: on_message)

        assert_received {:claude_message, %{event: :turn_failed}}
        ClaudeCode.stop_session(session)
      after
        File.rm_rf(test_root)
      end
    end
  end

  defp unique_tmp(prefix) do
    Path.join(System.tmp_dir!(), "symphony-elixir-#{prefix}-#{System.unique_integer([:positive])}")
  end

  defp write_fake_claude!(path) do
    File.write!(path, """
    #!/usr/bin/env bash
    echo '{"type":"system","subtype":"init","session_id":"sess-1"}'
    while IFS= read -r _line; do
      echo '{"type":"assistant","session_id":"sess-1","message":{"role":"assistant","content":[{"type":"text","text":"working"}]}}'
      echo '{"type":"result","subtype":"success","is_error":false,"session_id":"sess-1","result":"done","usage":{"input_tokens":100,"output_tokens":50}}'
    done
    """)

    File.chmod!(path, 0o755)
  end

  defp write_fake_claude_error!(path) do
    File.write!(path, """
    #!/usr/bin/env bash
    while IFS= read -r _line; do
      echo '{"type":"result","subtype":"error_max_turns","is_error":true,"session_id":"sess-9","usage":{"input_tokens":10,"output_tokens":5}}'
    done
    """)

    File.chmod!(path, 0o755)
  end
end
