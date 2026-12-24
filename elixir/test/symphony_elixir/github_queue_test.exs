defmodule SymphonyElixir.GitHubQueueTest do
  use SymphonyElixir.TestSupport
  alias SymphonyElixir.GitHub.Client

  @repo "example/team"
  @url "https://api.github.com/repos/" <> @repo
  @base "/repos/" <> @repo <> "/issues/"
  defp issue(n, attrs \\ %{}) do
    Map.merge(
      %{
        "number" => n,
        "title" => "Task",
        "state" => "open",
        "repository_url" => @url,
        "body" => "Acceptance criteria",
        "labels" => [%{"name" => "approved"}],
        "issue_dependencies_summary" => %{"blocked_by" => 0, "total_blocked_by" => 0}
      },
      attrs
    )
  end

  defp read(queue, replies, ids \\ nil) do
    settings = %{provider: %{"repo" => @repo, "token" => "fixture", "issue_queue" => queue}}

    request = fn "GET", @base <> suffix, params, nil, _ ->
      case Map.fetch!(replies, {suffix, params["page"]}) do
        status when is_integer(status) -> {:ok, %{status: status, body: %{}}}
        data -> {:ok, %{status: 200, body: data}}
      end
    end

    if ids do
      Client.fetch_issues_by_ids_for_test(ids, settings, request)
    else
      Client.fetch_issues_by_states_for_test(["open"], settings, request)
    end
  end

  defp responses(row, deps \\ []) do
    %{{"7", nil} => row, {"7/dependencies/blocked_by", 1} => deps}
  end

  test "only the explicitly prioritized issue is available on polling and refresh" do
    for ids <- [nil, ["7"]] do
      assert {:ok, [%{id: "7", dispatchable: true}]} = read([7, 8], responses(issue(7)), ids)
    end

    assert {:ok, []} = read([7, 8], %{}, ["8"])
    assert {:ok, []} = read([], %{})

    for bad <- [nil, "7", [7, 7], [0], ["7"]] do
      assert {:error, :invalid_github_issue_queue} = read(bad, %{})
    end
  end

  test "never advances to a lower priority issue on closure or incomplete evidence" do
    for row <- [
          issue(7, %{"state" => "closed"}),
          issue(7, %{"pull_request" => %{}}),
          issue(8),
          issue(7, %{"repository_url" => @url <> "-other"}),
          Map.delete(issue(7), "issue_dependencies_summary"),
          issue(7, %{"body" => "Depends on #999"}),
          issue(7, %{"issue_dependencies_summary" => %{"blocked_by" => 1, "total_blocked_by" => 1}})
        ] do
      assert {:ok, []} = read([7, 8], responses(row))
    end

    for status <- [202, 206, 403, 404, 500] do
      assert {:error, {:github_api_status, ^status}} = read([7], responses(status))
      assert {:error, {:github_api_status, ^status}} = read([7], responses(issue(7), status))
    end
  end

  test "summary and paginated dependencies must agree on distinct completed local issues" do
    closed = fn n -> issue(n, %{"state" => "closed", "state_reason" => "completed"}) end
    row = issue(7, %{"issue_dependencies_summary" => %{"blocked_by" => 0, "total_blocked_by" => 1}})
    assert {:ok, [%{id: "7"}]} = read([7], responses(row, [closed.(9)]))

    for deps <- [
          [],
          [issue(9)],
          [closed.(7)],
          [closed.(8), closed.(8)],
          [Map.put(closed.(9), "repository_url", @url <> "-other")],
          [Map.put(closed.(9), "state_reason", "not_planned")],
          [Map.put(closed.(9), "pull_request", %{})],
          %{}
        ] do
      assert {:ok, []} = read([7], responses(row, deps), ["7"])
    end

    assert {:ok, []} = read([7], responses(issue(7), [issue(9)]))
    row = issue(7, %{"issue_dependencies_summary" => %{"blocked_by" => 0, "total_blocked_by" => 101}})
    data = responses(row, Enum.map(11..110, closed))
    second = {"7/dependencies/blocked_by", 2}
    assert {:error, {:github_api_status, 403}} = read([7], Map.put(data, second, 403))
    assert {:ok, []} = read([7], Map.put(data, second, [closed.(11)]))
    assert {:ok, [%{id: "7"}]} = read([7], Map.put(data, second, [closed.(111)]))
  end

  @tag :tmp_dir
  test "one local attempt survives worker exit and rejects fresh runners before workspace creation", %{tmp_dir: root} do
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: root)
    alias SymphonyElixir.AgentRunner
    assert {:ok, [item]} = read([7], responses(issue(7)))
    assert {:error, :local_queue_only} = AgentRunner.reserve_queue(item, "host")
    tasks = for _ <- 1..12, do: Task.async(fn -> AgentRunner.reserve_queue(item, nil) end)
    assert %{{:error, :eexist} => 11, ok: 1} = Enum.frequencies(Task.await_many(tasks))
    assert File.read!(Path.join(root, ".github-queue-hold/issue")) == "example/team#7\n"
    assert {:ok, []} = read([7, 8], %{})
    assert {:ok, []} = read([8], %{})
    assert {:ok, []} = read([7], responses(issue(7, %{"state" => "closed"})), ["7"])
    assert {:ok, [fresh]} = read([7], responses(issue(7)), ["7"])
    assert {:skip, :missing} = Orchestrator.revalidate_issue_for_dispatch_for_test(fresh, fn ["7"] -> {:ok, [fresh]} end)
    assert_raise RuntimeError, ~r/eexist/, fn -> AgentRunner.run(fresh) end
    refute File.exists?(Path.join(root, "GH-7"))
  end
end
