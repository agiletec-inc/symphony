defmodule SymphonyElixir.GitHubTurnTest do
  use SymphonyElixir.TestSupport
  alias SymphonyElixir.AgentRunner
  alias SymphonyElixir.Tracker.Issue

  @tag :tmp_dir
  test "queued work checks the reserved issue before starting a session and again before sending", %{tmp_dir: root} do
    item = %Issue{
      id: "7",
      identifier: "GH-7",
      state: "open",
      title: "Work",
      description: "approved",
      labels: ["pilot"],
      dispatchable: true,
      native_ref: %{"repo" => "example/team", "number" => 7, "serial_queue" => true}
    }

    current = {:ok, [item]}

    for {response, index} <-
          Enum.with_index([
            {:ok, []},
            {:error, :denied},
            {:ok, [%{item | state: "closed"}]},
            {:ok, [%{item | labels: []}]},
            {:ok, [%{item | description: "changed"}]},
            {:ok, [%{item | native_ref: %{"repo" => "other/team"}}]},
            {:ok, [item, item]},
            {:ok, [%{item | blocked_by: [%{id: "9"}]}]}
          ]) do
      dir = Path.join(root, Integer.to_string(index))
      setup_actor(dir)

      assert_raise RuntimeError, ~r/queue_snapshot_changed/, fn ->
        AgentRunner.run(item, nil, issue_state_fetcher: fn ["7"] -> response end)
      end

      refute File.exists?(Path.join(dir, "started"))
      assert File.dir?(Path.join(dir, ".github-queue-hold"))
    end

    for {result, name} <- [{current, "valid"}, {{:ok, []}, "late"}] do
      dir = Path.join(root, name)
      setup_actor(dir)
      fetch = fn ["7"] -> if File.exists?(Path.join(dir, "started")), do: result, else: current end

      if name == "valid" do
        assert :ok = AgentRunner.run(item, nil, issue_state_fetcher: fetch)
        assert File.read!(Path.join(dir, "turns")) == "turn\n"
      else
        assert_raise RuntimeError, ~r/queue_snapshot_changed/, fn ->
          AgentRunner.run(item, nil, issue_state_fetcher: fetch)
        end

        assert File.exists?(Path.join(dir, "started"))
        refute File.exists?(Path.join(dir, "turns"))
      end
    end
  end

  defp setup_actor(dir) do
    File.mkdir_p!(dir)
    actor = Path.join(dir, "actor")

    File.write!(actor, """
    #!/bin/sh
    touch '#{dir}/started'
    while IFS= read -r line; do
      case "$line" in
        *'"method":"initialize"'*) echo '{"id":1,"result":{}}' ;;
        *'"method":"thread/start"'*) echo '{"id":2,"result":{"thread":{"id":"fake"}}}' ;;
        *'"method":"turn/start"'*)
          echo turn >> '#{dir}/turns'
          echo '{"id":3,"result":{"turn":{"id":"fake-1"}}}'
          echo '{"method":"turn/completed"}' ;;
      esac
    done
    """)

    File.chmod!(actor, 0o700)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "memory",
      tracker_active_states: ["open"],
      tracker_required_labels: ["pilot"],
      workspace_root: dir,
      codex_command: actor,
      max_turns: 2
    )
  end
end
