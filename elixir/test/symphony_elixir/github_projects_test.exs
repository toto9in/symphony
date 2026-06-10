defmodule SymphonyElixir.GitHubProjectsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.GitHubProjects.Adapter
  alias SymphonyElixir.GitHubProjects.Client

  defmodule FakeGitHubProjectsClient do
    def fetch_candidate_issues do
      send(self(), :github_fetch_candidate_issues_called)
      {:ok, [:candidate]}
    end

    def fetch_issues_by_states(states) do
      send(self(), {:github_fetch_issues_by_states_called, states})
      {:ok, states}
    end

    def fetch_issue_states_by_ids(issue_ids) do
      send(self(), {:github_fetch_issue_states_by_ids_called, issue_ids})
      {:ok, issue_ids}
    end

    def create_comment(issue_id, body) do
      send(self(), {:github_create_comment_called, issue_id, body})
      :ok
    end

    def update_issue_state(issue_id, state_name) do
      send(self(), {:github_update_issue_state_called, issue_id, state_name})
      :ok
    end
  end

  setup do
    client_module = Application.get_env(:symphony_elixir, :github_projects_client_module)
    request_fun = Application.get_env(:symphony_elixir, :github_projects_request_fun)

    on_exit(fn ->
      restore_app_env(:github_projects_client_module, client_module)
      restore_app_env(:github_projects_request_fun, request_fun)
    end)

    :ok
  end

  test "tracker delegates to github project adapter" do
    Application.put_env(:symphony_elixir, :github_projects_client_module, FakeGitHubProjectsClient)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "github_project",
      tracker_api_token: "github-token",
      tracker_project_slug: nil,
      tracker_owner_type: "org",
      tracker_owner: "GraoDireto",
      tracker_project_number: 5
    )

    assert SymphonyElixir.Tracker.adapter() == Adapter
    assert {:ok, [:candidate]} = SymphonyElixir.Tracker.fetch_candidate_issues()
    assert_receive :github_fetch_candidate_issues_called

    assert {:ok, ["Ready"]} = SymphonyElixir.Tracker.fetch_issues_by_states(["Ready"])
    assert_receive {:github_fetch_issues_by_states_called, ["Ready"]}

    assert {:ok, ["issue-1"]} = SymphonyElixir.Tracker.fetch_issue_states_by_ids(["issue-1"])
    assert_receive {:github_fetch_issue_states_by_ids_called, ["issue-1"]}

    assert :ok = SymphonyElixir.Tracker.create_comment("issue-1", "comment")
    assert_receive {:github_create_comment_called, "issue-1", "comment"}

    assert :ok = SymphonyElixir.Tracker.update_issue_state("issue-1", "Done")
    assert_receive {:github_update_issue_state_called, "issue-1", "Done"}
  end

  test "project metadata requires the configured status field and workflow options" do
    assert {:ok, metadata} = Client.decode_project_metadata_for_test(project_metadata_body(), "Status")

    assert metadata.project_id == "project-1"
    assert metadata.status_field == "Status"
    assert metadata.status_field_id == "status-field-1"
    assert metadata.status_options["ready"].id == "ready-option"
    assert metadata.status_options["in progress"].id == "in-progress-option"

    body = put_in(project_metadata_body(), ["data", "organization", "projectV2", "fields", "nodes"], [])
    assert {:error, :github_status_field_not_found} = Client.decode_project_metadata_for_test(body, "Status")

    body =
      update_in(
        project_metadata_body(),
        ["data", "organization", "projectV2", "fields", "nodes", Access.at(0), "options"],
        &Enum.reject(&1, fn %{"name" => name} -> name == "In review" end)
      )

    assert {:error, {:github_missing_status_options, ["In review"]}} =
             Client.decode_project_metadata_for_test(body, "Status")
  end

  test "normalizes github project issue item using project status" do
    issue = Client.normalize_project_item_for_test(project_item("item-1", "issue-1", "Ready"), "Status")

    assert %Issue{} = issue
    assert issue.id == "issue-1"
    assert issue.identifier == "GraoDireto/symphony#42"
    assert issue.title == "Implement GitHub Projects"
    assert issue.description == "Issue body"
    assert issue.state == "Ready"
    assert issue.tracker_kind == "github_project"
    assert issue.tracker_item_id == "item-1"
    assert issue.source_id == "issue-1"
    assert issue.labels == ["symphony", "backend"]
    assert issue.assignee_id == "antonio"
    assert issue.assigned_to_worker == true
    assert issue.metadata.github_issue_state == "OPEN"
    assert issue.metadata.repository == "GraoDireto/symphony"
    assert issue.metadata.number == 42

    assignee_filter = %{match_values: MapSet.new(["someone-else"])}
    issue = Client.normalize_project_item_for_test(project_item("item-1", "issue-1", "Ready"), "Status", assignee_filter)
    assert issue.assigned_to_worker == false

    refute Client.normalize_project_item_for_test(%{"id" => "item-2", "content" => %{"__typename" => "PullRequest"}}, "Status")
    refute Client.normalize_project_item_for_test(%{"id" => "item-3", "type" => "REDACTED"}, "Status")
  end

  test "fetches project issues with pagination" do
    metadata = metadata()
    parent = self()

    graphql_fun = fn query, variables ->
      send(parent, {:github_items_query, query, variables})

      case variables.after do
        nil -> {:ok, project_items_body([project_item("item-1", "issue-1", "Ready")], true, "cursor-1")}
        "cursor-1" -> {:ok, project_items_body([project_item("item-2", "issue-2", "Done")], false, nil)}
      end
    end

    assert {:ok, issues} = Client.fetch_project_issues_for_test(metadata, graphql_fun)
    assert Enum.map(issues, & &1.id) == ["issue-1", "issue-2"]

    assert_receive {:github_items_query, query, %{projectId: "project-1", after: nil}}
    assert query =~ "ProjectV2"
    assert_receive {:github_items_query, _query, %{projectId: "project-1", after: "cursor-1"}}
  end

  test "client filters candidates and updates project status with project item id" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "github_project",
      tracker_api_token: "github-token",
      tracker_project_slug: nil,
      tracker_owner_type: "org",
      tracker_owner: "GraoDireto",
      tracker_project_number: 5
    )

    parent = self()

    Application.put_env(:symphony_elixir, :github_projects_request_fun, fn payload, headers ->
      send(parent, {:github_request, payload, headers})
      query = payload["query"]
      variables = payload["variables"]

      cond do
        query =~ "SymphonyGitHubOrganizationProject" ->
          {:ok, %{status: 200, body: project_metadata_body()}}

        query =~ "SymphonyGitHubProjectItems" and variables.after == nil ->
          {:ok,
           %{
             status: 200,
             body:
               project_items_body(
                 [
                   project_item("item-ready", "issue-ready", "Ready"),
                   project_item("item-review", "issue-review", "In review")
                 ],
                 false,
                 nil
               )
           }}

        query =~ "SymphonyGitHubUpdateProjectStatus" ->
          assert variables.projectId == "project-1"
          assert variables.itemId == "item-ready"
          assert variables.fieldId == "status-field-1"
          assert variables.optionId == "done-option"

          {:ok,
           %{
             status: 200,
             body: %{
               "data" => %{
                 "updateProjectV2ItemFieldValue" => %{"projectV2Item" => %{"id" => "item-ready"}}
               }
             }
           }}

        query =~ "SymphonyGitHubCreateComment" ->
          assert variables.issueId == "issue-ready"
          assert variables.body == "hello"

          {:ok,
           %{
             status: 200,
             body: %{
               "data" => %{"addComment" => %{"commentEdge" => %{"node" => %{"id" => "comment-1"}}}}
             }
           }}
      end
    end)

    assert {:ok, [%Issue{id: "issue-ready"}]} = Client.fetch_candidate_issues()
    assert :ok = Client.update_issue_state("issue-ready", "Done")
    assert :ok = Client.create_comment("issue-ready", "hello")

    assert_receive {:github_request, _payload, headers}
    assert {"Authorization", "Bearer github-token"} in headers
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  defp restore_app_env(key, value), do: Application.put_env(:symphony_elixir, key, value)

  defp metadata do
    %{
      project_id: "project-1",
      status_field: "Status",
      status_field_id: "status-field-1",
      status_options: %{
        "backlog" => %{id: "backlog-option", name: "Backlog"},
        "ready" => %{id: "ready-option", name: "Ready"},
        "in progress" => %{id: "in-progress-option", name: "In progress"},
        "in review" => %{id: "in-review-option", name: "In review"},
        "done" => %{id: "done-option", name: "Done"}
      }
    }
  end

  defp project_metadata_body do
    %{
      "data" => %{
        "organization" => %{
          "projectV2" => %{
            "id" => "project-1",
            "fields" => %{
              "nodes" => [
                %{
                  "__typename" => "ProjectV2SingleSelectField",
                  "id" => "status-field-1",
                  "name" => "Status",
                  "options" => [
                    %{"id" => "backlog-option", "name" => "Backlog"},
                    %{"id" => "ready-option", "name" => "Ready"},
                    %{"id" => "in-progress-option", "name" => "In progress"},
                    %{"id" => "in-review-option", "name" => "In review"},
                    %{"id" => "done-option", "name" => "Done"}
                  ]
                }
              ]
            }
          }
        }
      }
    }
  end

  defp project_items_body(items, has_next_page, end_cursor) do
    %{
      "data" => %{
        "node" => %{
          "items" => %{
            "nodes" => items,
            "pageInfo" => %{"hasNextPage" => has_next_page, "endCursor" => end_cursor}
          }
        }
      }
    }
  end

  defp project_item(item_id, issue_id, status) do
    %{
      "id" => item_id,
      "type" => "ISSUE",
      "fieldValues" => %{
        "nodes" => [
          %{
            "__typename" => "ProjectV2ItemFieldSingleSelectValue",
            "name" => status,
            "field" => %{"name" => "Status"}
          }
        ]
      },
      "content" => %{
        "__typename" => "Issue",
        "id" => issue_id,
        "number" => 42,
        "title" => "Implement GitHub Projects",
        "body" => "Issue body",
        "url" => "https://github.com/GraoDireto/symphony/issues/42",
        "state" => "OPEN",
        "closed" => false,
        "repository" => %{"nameWithOwner" => "GraoDireto/symphony"},
        "labels" => %{"nodes" => [%{"name" => " Symphony "}, %{"name" => "backend"}]},
        "assignees" => %{"nodes" => [%{"id" => "user-1", "login" => "antonio"}]},
        "createdAt" => "2026-01-01T00:00:00Z",
        "updatedAt" => "2026-01-02T00:00:00Z"
      }
    }
  end
end
