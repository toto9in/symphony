defmodule SymphonyElixir.GitHubProjects.Client do
  @moduledoc """
  Thin GitHub GraphQL client for polling GitHub ProjectV2 issues.
  """

  require Logger
  alias SymphonyElixir.{Config, Tracker.Issue}

  @item_page_size 50
  @relation_page_size 50
  @field_page_size 50
  @max_error_body_log_bytes 1_000
  @required_status_options ["Backlog", "Ready", "In progress", "In review", "Done"]

  @organization_project_query """
  query SymphonyGitHubOrganizationProject($owner: String!, $number: Int!) {
    organization(login: $owner) {
      projectV2(number: $number) {
        id
        fields(first: 50) {
          nodes {
            __typename
            ... on ProjectV2FieldCommon {
              id
              name
            }
            ... on ProjectV2SingleSelectField {
              id
              name
              options {
                id
                name
              }
            }
          }
        }
      }
    }
  }
  """

  @user_project_query """
  query SymphonyGitHubUserProject($owner: String!, $number: Int!) {
    user(login: $owner) {
      projectV2(number: $number) {
        id
        fields(first: 50) {
          nodes {
            __typename
            ... on ProjectV2FieldCommon {
              id
              name
            }
            ... on ProjectV2SingleSelectField {
              id
              name
              options {
                id
                name
              }
            }
          }
        }
      }
    }
  }
  """

  @items_query """
  query SymphonyGitHubProjectItems($projectId: ID!, $first: Int!, $after: String, $fieldFirst: Int!, $labelFirst: Int!, $assigneeFirst: Int!) {
    node(id: $projectId) {
      ... on ProjectV2 {
        items(first: $first, after: $after) {
          nodes {
            id
            type
            fieldValues(first: $fieldFirst) {
              nodes {
                __typename
                ... on ProjectV2ItemFieldSingleSelectValue {
                  name
                  field {
                    ... on ProjectV2FieldCommon {
                      name
                    }
                  }
                }
              }
            }
            content {
              __typename
              ... on Issue {
                id
                number
                title
                body
                url
                state
                closed
                repository {
                  nameWithOwner
                }
                labels(first: $labelFirst) {
                  nodes {
                    name
                  }
                }
                assignees(first: $assigneeFirst) {
                  nodes {
                    id
                    login
                  }
                }
                createdAt
                updatedAt
              }
              ... on PullRequest {
                id
              }
              ... on DraftIssue {
                id
                title
                body
              }
            }
          }
          pageInfo {
            hasNextPage
            endCursor
          }
        }
      }
    }
  }
  """

  @viewer_query """
  query SymphonyGitHubViewer {
    viewer {
      id
      login
    }
  }
  """

  @create_comment_mutation """
  mutation SymphonyGitHubCreateComment($issueId: ID!, $body: String!) {
    addComment(input: {subjectId: $issueId, body: $body}) {
      commentEdge {
        node {
          id
        }
      }
    }
  }
  """

  @update_status_mutation """
  mutation SymphonyGitHubUpdateProjectStatus($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
    updateProjectV2ItemFieldValue(input: {projectId: $projectId, itemId: $itemId, fieldId: $fieldId, value: {singleSelectOptionId: $optionId}}) {
      projectV2Item {
        id
      }
    }
  }
  """

  @type project_metadata :: %{
          project_id: String.t(),
          status_field: String.t(),
          status_field_id: String.t(),
          status_options: map()
        }

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    with {:ok, issues} <- fetch_project_issues_with_routing() do
      {:ok, filter_issues_by_states(issues, Config.settings!().tracker.active_states)}
    end
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names) when is_list(state_names) do
    normalized_states = Enum.map(state_names, &to_string/1) |> Enum.uniq()

    if normalized_states == [] do
      {:ok, []}
    else
      with {:ok, issues} <- fetch_project_issues(nil) do
        {:ok, filter_issues_by_states(issues, normalized_states)}
      end
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) when is_list(issue_ids) do
    ids = Enum.uniq(issue_ids)

    case ids do
      [] ->
        {:ok, []}

      ids ->
        issue_order_index = issue_order_index(ids)
        wanted_ids = MapSet.new(ids)

        with {:ok, issues} <- fetch_project_issues_with_routing() do
          issues
          |> Enum.filter(fn %Issue{id: id} -> MapSet.member?(wanted_ids, id) end)
          |> sort_issues_by_requested_ids(issue_order_index)
          |> then(&{:ok, &1})
        end
    end
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    with {:ok, response} <- graphql(@create_comment_mutation, %{issueId: issue_id, body: body}),
         comment_id when is_binary(comment_id) <-
           get_in(response, ["data", "addComment", "commentEdge", "node", "id"]) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :github_comment_create_failed}
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name)
      when is_binary(issue_id) and is_binary(state_name) do
    with {:ok, metadata} <- project_metadata(),
         {:ok, issue} <- fetch_issue_in_project(issue_id, metadata),
         {:ok, option_id} <- status_option_id(metadata, state_name),
         {:ok, response} <-
           graphql(@update_status_mutation, %{
             projectId: metadata.project_id,
             itemId: issue.tracker_item_id,
             fieldId: metadata.status_field_id,
             optionId: option_id
           }),
         item_id when is_binary(item_id) <-
           get_in(response, ["data", "updateProjectV2ItemFieldValue", "projectV2Item", "id"]) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :github_issue_update_failed}
    end
  end

  @spec graphql(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def graphql(query, variables \\ %{}, opts \\ [])
      when is_binary(query) and is_map(variables) and is_list(opts) do
    payload = build_graphql_payload(query, variables, Keyword.get(opts, :operation_name))

    request_fun =
      Keyword.get(
        opts,
        :request_fun,
        Application.get_env(:symphony_elixir, :github_projects_request_fun, &post_graphql_request/2)
      )

    with {:ok, headers} <- graphql_headers(),
         {:ok, %{status: 200, body: body}} <- request_fun.(payload, headers) do
      {:ok, body}
    else
      {:ok, response} ->
        Logger.error(
          "GitHub GraphQL request failed status=#{response.status}" <>
            github_error_context(payload, response)
        )

        {:error, {:github_api_status, response.status}}

      {:error, reason} ->
        Logger.error("GitHub GraphQL request failed: #{inspect(reason)}")
        {:error, {:github_api_request, reason}}
    end
  end

  @doc false
  @spec normalize_project_item_for_test(map(), String.t(), map() | nil) :: Issue.t() | nil
  def normalize_project_item_for_test(item, status_field, assignee_filter \\ nil)
      when is_map(item) and is_binary(status_field) do
    normalize_project_item(item, status_field, assignee_filter)
  end

  @doc false
  @spec decode_project_metadata_for_test(map(), String.t()) :: {:ok, project_metadata()} | {:error, term()}
  def decode_project_metadata_for_test(body, status_field) when is_map(body) and is_binary(status_field) do
    decode_project_metadata(body, status_field)
  end

  @doc false
  @spec fetch_project_issues_for_test(project_metadata(), (String.t(), map() -> {:ok, map()} | {:error, term()})) ::
          {:ok, [Issue.t()]} | {:error, term()}
  def fetch_project_issues_for_test(metadata, graphql_fun)
      when is_map(metadata) and is_function(graphql_fun, 2) do
    do_fetch_project_issues(metadata, nil, graphql_fun)
  end

  defp fetch_project_issues_with_routing do
    with {:ok, assignee_filter} <- routing_assignee_filter() do
      fetch_project_issues(assignee_filter)
    end
  end

  defp fetch_project_issues(assignee_filter) do
    with {:ok, metadata} <- project_metadata() do
      do_fetch_project_issues(metadata, assignee_filter, &graphql/2)
    end
  end

  defp fetch_issue_in_project(issue_id, metadata) do
    with {:ok, issues} <- do_fetch_project_issues(metadata, nil, &graphql/2) do
      case Enum.find(issues, &(&1.id == issue_id)) do
        %Issue{} = issue -> {:ok, issue}
        nil -> {:error, :github_project_item_not_found}
      end
    end
  end

  defp project_metadata do
    tracker = Config.settings!().tracker

    with {:ok, body} <-
           graphql(project_query(tracker.owner_type), %{
             owner: tracker.owner,
             number: tracker.project_number
           }) do
      decode_project_metadata(body, tracker.status_field)
    end
  end

  defp project_query("user"), do: @user_project_query
  defp project_query(_owner_type), do: @organization_project_query

  defp decode_project_metadata(%{"errors" => errors}, _status_field) do
    {:error, {:github_graphql_errors, errors}}
  end

  defp decode_project_metadata(body, status_field) when is_map(body) do
    project =
      get_in(body, ["data", "organization", "projectV2"]) ||
        get_in(body, ["data", "user", "projectV2"])

    case project do
      nil ->
        {:error, :github_project_not_found}

      %{"id" => project_id, "fields" => %{"nodes" => fields}} ->
        with %{"id" => status_field_id, "options" => options} <- find_status_field(fields, status_field),
             {:ok, status_options} <- decode_status_options(options) do
          metadata = %{
            project_id: project_id,
            status_field: status_field,
            status_field_id: status_field_id,
            status_options: status_options
          }

          validate_required_status_options(metadata)
        else
          nil -> {:error, :github_status_field_not_found}
          {:error, reason} -> {:error, reason}
          _ -> {:error, :github_project_unknown_payload}
        end

      _ ->
        {:error, :github_project_unknown_payload}
    end
  end

  defp decode_project_metadata(_body, _status_field), do: {:error, :github_project_unknown_payload}

  defp find_status_field(fields, status_field) when is_list(fields) do
    Enum.find(fields, fn
      %{"__typename" => "ProjectV2SingleSelectField", "name" => name} ->
        normalize_name(name) == normalize_name(status_field)

      _ ->
        false
    end)
  end

  defp find_status_field(_fields, _status_field), do: nil

  defp decode_status_options(options) when is_list(options) do
    options =
      Map.new(options, fn
        %{"id" => id, "name" => name} when is_binary(id) and is_binary(name) ->
          {normalize_name(name), %{id: id, name: name}}

        _ ->
          {"", nil}
      end)
      |> Map.delete("")

    {:ok, options}
  end

  defp decode_status_options(_options), do: {:error, :github_status_field_not_single_select}

  defp validate_required_status_options(metadata) do
    missing =
      Enum.reject(@required_status_options, fn option ->
        Map.has_key?(metadata.status_options, normalize_name(option))
      end)

    case missing do
      [] -> {:ok, metadata}
      missing -> {:error, {:github_missing_status_options, missing}}
    end
  end

  defp do_fetch_project_issues(metadata, assignee_filter, graphql_fun) do
    do_fetch_project_issues_page(metadata, assignee_filter, graphql_fun, nil, [])
  end

  defp do_fetch_project_issues_page(metadata, assignee_filter, graphql_fun, after_cursor, acc_issues) do
    case graphql_fun.(@items_query, %{
           projectId: metadata.project_id,
           first: @item_page_size,
           after: after_cursor,
           fieldFirst: @field_page_size,
           labelFirst: @relation_page_size,
           assigneeFirst: @relation_page_size
         }) do
      {:ok, body} ->
        with {:ok, issues, page_info} <- decode_items_page(body, metadata.status_field, assignee_filter) do
          updated_acc = prepend_page_issues(issues, acc_issues)

          case next_page_cursor(page_info) do
            {:ok, next_cursor} ->
              do_fetch_project_issues_page(metadata, assignee_filter, graphql_fun, next_cursor, updated_acc)

            :done ->
              {:ok, finalize_paginated_issues(updated_acc)}

            {:error, reason} ->
              {:error, reason}
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_items_page(%{"errors" => errors}, _status_field, _assignee_filter) do
    {:error, {:github_graphql_errors, errors}}
  end

  defp decode_items_page(
         %{
           "data" => %{
             "node" => %{
               "items" => %{
                 "nodes" => nodes,
                 "pageInfo" => %{"hasNextPage" => has_next_page, "endCursor" => end_cursor}
               }
             }
           }
         },
         status_field,
         assignee_filter
       )
       when is_list(nodes) do
    issues =
      nodes
      |> Enum.map(&normalize_project_item(&1, status_field, assignee_filter))
      |> Enum.reject(&is_nil/1)

    {:ok, issues, %{has_next_page: has_next_page == true, end_cursor: end_cursor}}
  end

  defp decode_items_page(_body, _status_field, _assignee_filter), do: {:error, :github_project_unknown_payload}

  defp normalize_project_item(%{"id" => item_id, "content" => %{"__typename" => "Issue"} = content} = item, status_field, assignee_filter) do
    assignees = extract_assignees(content)

    %Issue{
      id: content["id"],
      identifier: github_issue_identifier(content),
      title: content["title"],
      description: content["body"],
      priority: nil,
      state: extract_status(item, status_field),
      branch_name: nil,
      url: content["url"],
      assignee_id: first_assignee_login(assignees),
      tracker_kind: "github_project",
      tracker_item_id: item_id,
      source_id: content["id"],
      blocked_by: [],
      labels: extract_labels(content),
      assigned_to_worker: assigned_to_worker?(assignees, assignee_filter),
      created_at: parse_datetime(content["createdAt"]),
      updated_at: parse_datetime(content["updatedAt"]),
      metadata: %{
        github_issue_state: content["state"],
        github_issue_closed: content["closed"] == true,
        repository: get_in(content, ["repository", "nameWithOwner"]),
        number: content["number"],
        assignees: assignees
      }
    }
  end

  defp normalize_project_item(_item, _status_field, _assignee_filter), do: nil

  defp github_issue_identifier(content) do
    repository = get_in(content, ["repository", "nameWithOwner"])
    number = content["number"]

    cond do
      is_binary(repository) and is_integer(number) -> "#{repository}##{number}"
      is_binary(repository) and is_binary(number) -> "#{repository}##{number}"
      is_binary(content["id"]) -> content["id"]
      true -> nil
    end
  end

  defp extract_status(%{"fieldValues" => %{"nodes" => values}}, status_field) when is_list(values) do
    values
    |> Enum.find(fn
      %{
        "__typename" => "ProjectV2ItemFieldSingleSelectValue",
        "field" => %{"name" => field_name}
      } ->
        normalize_name(field_name) == normalize_name(status_field)

      _ ->
        false
    end)
    |> case do
      %{"name" => name} -> name
      _ -> nil
    end
  end

  defp extract_status(_item, _status_field), do: nil

  defp extract_labels(%{"labels" => %{"nodes" => labels}}) when is_list(labels) do
    labels
    |> Enum.map(& &1["name"])
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&(String.trim(&1) |> String.downcase()))
  end

  defp extract_labels(_content), do: []

  defp extract_assignees(%{"assignees" => %{"nodes" => assignees}}) when is_list(assignees) do
    Enum.flat_map(assignees, fn
      %{"id" => id, "login" => login} when is_binary(login) ->
        [%{id: id, login: login}]

      _ ->
        []
    end)
  end

  defp extract_assignees(_content), do: []

  defp first_assignee_login([%{login: login} | _]) when is_binary(login), do: login
  defp first_assignee_login(_assignees), do: nil

  defp assigned_to_worker?(_assignees, nil), do: true

  defp assigned_to_worker?(assignees, %{match_values: match_values})
       when is_list(assignees) and is_struct(match_values, MapSet) do
    Enum.any?(assignees, fn assignee ->
      assignee
      |> assignee_match_values()
      |> Enum.any?(&MapSet.member?(match_values, &1))
    end)
  end

  defp assigned_to_worker?(_assignees, _assignee_filter), do: false

  defp assignee_match_values(%{id: id, login: login}) do
    [id, login]
    |> Enum.map(&normalize_assignee_match_value/1)
    |> Enum.reject(&is_nil/1)
  end

  defp routing_assignee_filter do
    case Config.settings!().tracker.assignee do
      nil ->
        {:ok, nil}

      assignee ->
        build_assignee_filter(assignee)
    end
  end

  defp build_assignee_filter(assignee) when is_binary(assignee) do
    case normalize_assignee_match_value(assignee) do
      nil ->
        {:ok, nil}

      "me" ->
        resolve_viewer_assignee_filter()

      normalized ->
        {:ok, %{configured_assignee: assignee, match_values: MapSet.new([normalized])}}
    end
  end

  defp resolve_viewer_assignee_filter do
    case graphql(@viewer_query, %{}) do
      {:ok, %{"data" => %{"viewer" => %{"id" => id, "login" => login}}}} ->
        match_values =
          [id, login]
          |> Enum.map(&normalize_assignee_match_value/1)
          |> Enum.reject(&is_nil/1)
          |> MapSet.new()

        if MapSet.size(match_values) == 0 do
          {:error, :missing_github_viewer_identity}
        else
          {:ok, %{configured_assignee: "me", match_values: match_values}}
        end

      {:ok, _body} ->
        {:error, :missing_github_viewer_identity}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp status_option_id(metadata, state_name) do
    case Map.get(metadata.status_options, normalize_name(state_name)) do
      %{id: id} when is_binary(id) -> {:ok, id}
      _ -> {:error, :github_status_option_not_found}
    end
  end

  defp filter_issues_by_states(issues, state_names) when is_list(issues) and is_list(state_names) do
    normalized_states = MapSet.new(state_names, &normalize_name/1)

    Enum.filter(issues, fn %Issue{state: state} ->
      MapSet.member?(normalized_states, normalize_name(state))
    end)
  end

  defp prepend_page_issues(issues, acc_issues) when is_list(issues) and is_list(acc_issues) do
    Enum.reverse(issues, acc_issues)
  end

  defp finalize_paginated_issues(acc_issues) when is_list(acc_issues), do: Enum.reverse(acc_issues)

  defp next_page_cursor(%{has_next_page: true, end_cursor: end_cursor})
       when is_binary(end_cursor) and byte_size(end_cursor) > 0 do
    {:ok, end_cursor}
  end

  defp next_page_cursor(%{has_next_page: true}), do: {:error, :github_missing_end_cursor}
  defp next_page_cursor(_), do: :done

  defp issue_order_index(ids) when is_list(ids) do
    ids
    |> Enum.with_index()
    |> Map.new()
  end

  defp sort_issues_by_requested_ids(issues, issue_order_index)
       when is_list(issues) and is_map(issue_order_index) do
    fallback_index = map_size(issue_order_index)

    Enum.sort_by(issues, fn
      %Issue{id: issue_id} -> Map.get(issue_order_index, issue_id, fallback_index)
      _ -> fallback_index
    end)
  end

  defp build_graphql_payload(query, variables, operation_name) do
    %{
      "query" => query,
      "variables" => variables
    }
    |> maybe_put_operation_name(operation_name)
  end

  defp maybe_put_operation_name(payload, operation_name) when is_binary(operation_name) do
    trimmed = String.trim(operation_name)

    if trimmed == "" do
      payload
    else
      Map.put(payload, "operationName", trimmed)
    end
  end

  defp maybe_put_operation_name(payload, _operation_name), do: payload

  defp graphql_headers do
    case Config.settings!().tracker.api_key do
      nil ->
        {:error, :missing_github_api_token}

      token ->
        {:ok,
         [
           {"Authorization", "Bearer #{token}"},
           {"Content-Type", "application/json"}
         ]}
    end
  end

  defp post_graphql_request(payload, headers) do
    Req.post(Config.settings!().tracker.endpoint,
      headers: headers,
      json: payload,
      connect_options: [timeout: 30_000]
    )
  end

  defp github_error_context(payload, response) when is_map(payload) do
    operation_name =
      case Map.get(payload, "operationName") do
        name when is_binary(name) and name != "" -> " operation=#{name}"
        _ -> ""
      end

    body =
      response
      |> Map.get(:body)
      |> summarize_error_body()

    operation_name <> " body=" <> body
  end

  defp summarize_error_body(body) when is_binary(body) do
    body
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> truncate_error_body()
    |> inspect()
  end

  defp summarize_error_body(body) do
    body
    |> inspect(limit: 20, printable_limit: @max_error_body_log_bytes)
    |> truncate_error_body()
  end

  defp truncate_error_body(body) when is_binary(body) do
    if byte_size(body) > @max_error_body_log_bytes do
      binary_part(body, 0, @max_error_body_log_bytes) <> "...<truncated>"
    else
      body
    end
  end

  defp normalize_name(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_name(value), do: value |> to_string() |> normalize_name()

  defp normalize_assignee_match_value(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_assignee_match_value(_value), do: nil

  defp parse_datetime(nil), do: nil

  defp parse_datetime(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end
end
