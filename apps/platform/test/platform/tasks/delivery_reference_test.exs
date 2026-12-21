defmodule Platform.Tasks.DeliveryReferenceTest do
  @moduledoc """
  `async: false` because the runner seam is pinned through application
  env, which is global. Every pin is restored in `on_exit`.
  """
  use ExUnit.Case, async: false

  alias Platform.Tasks.DeliveryReference

  @repo "https://github.com/Startup-Suite/core"

  defmodule StubRunner do
    @moduledoc false
    @behaviour Platform.Tasks.DeliveryReference.Runner

    @impl true
    def commit(_slug, sha), do: reply({:commit, sha})

    @impl true
    def pull_request(_slug, number), do: reply({:pr, number})

    defp reply(key) do
      responses = Application.get_env(:platform, :delivery_reference_stub, %{})
      Map.get(responses, key, {:error, :not_found})
    end
  end

  defmodule GhMissingRunner do
    @moduledoc """
    Stands in for a server whose image shipped without the `gh` binary —
    the state the production image has actually been in.
    """
    @behaviour Platform.Tasks.DeliveryReference.Runner

    @message "`gh` (GitHub CLI) not found on PATH"

    @impl true
    def commit(_slug, _sha), do: {:error, {:unavailable, @message}}

    @impl true
    def pull_request(_slug, _number), do: {:error, {:unavailable, @message}}
  end

  defmodule SiblingStubRunner do
    @moduledoc """
    Slug-aware stub for `resolve/3`. Every call is sent to the calling
    process as `{:runner_call, call}`, so a test can assert that a refusal
    happened before GitHub was asked anything.
    """
    @behaviour Platform.Tasks.DeliveryReference.Runner

    @impl true
    def commit(slug, sha), do: reply({:commit, slug, sha})

    @impl true
    def pull_request(slug, number), do: reply({:pr, slug, number})

    @impl true
    def default_branch(slug), do: reply({:default_branch, slug})

    defp reply(key) do
      send(self(), {:runner_call, key})
      responses = Application.get_env(:platform, :delivery_reference_stub, %{})
      Map.get(responses, key, {:error, :not_found})
    end
  end

  defmodule NoDefaultBranchRunner do
    @moduledoc "A runner that predates `default_branch/1` (the callback is optional)."
    @behaviour Platform.Tasks.DeliveryReference.Runner

    @impl true
    def commit(_slug, _sha), do: {:error, :not_found}

    @impl true
    def pull_request(slug, number) do
      responses = Application.get_env(:platform, :delivery_reference_stub, %{})
      Map.get(responses, {:pr, slug, number}, {:error, :not_found})
    end
  end

  defp pin_runner(module) do
    previous = Application.get_env(:platform, :delivery_reference)
    Application.put_env(:platform, :delivery_reference, runner: module)

    on_exit(fn ->
      case previous do
        nil -> Application.delete_env(:platform, :delivery_reference)
        value -> Application.put_env(:platform, :delivery_reference, value)
      end
    end)
  end

  defp pin_responses(map) do
    previous = Application.get_env(:platform, :delivery_reference_stub)
    Application.put_env(:platform, :delivery_reference_stub, map)

    on_exit(fn ->
      case previous do
        nil -> Application.delete_env(:platform, :delivery_reference_stub)
        value -> Application.put_env(:platform, :delivery_reference_stub, value)
      end
    end)
  end

  @project "https://github.com/ExampleOrg/app-core"
  @sibling "ExampleOrg/app-cloud"
  @other_owner "OtherOrg/app-cloud"

  defp sibling_pr(slug, task_id, overrides \\ %{}) do
    Map.merge(
      %{
        "state" => "MERGED",
        "mergedAt" => "2026-12-20T10:00:00Z",
        "mergeCommit" => %{"oid" => "c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00"},
        "url" => "https://github.com/#{slug}/pull/68",
        "headRefName" => "task/" <> task_id,
        "baseRefName" => "main",
        "isCrossRepository" => false
      },
      overrides
    )
  end

  defp pin_sibling(slug, pr, default \\ {:ok, "main"}) do
    pin_responses(%{{:pr, slug, 68} => {:ok, pr}, {:default_branch, slug} => default})
  end

  defp ref(slug, kind \\ "pull/68") do
    {:ok, ref} = DeliveryReference.parse("https://github.com/#{slug}/#{kind}")
    ref
  end

  describe "parse/1" do
    test "refuses free text, and the positive control shows the refusal is not blanket" do
      # NEGATIVE: none of these names an object anyone can check.
      for free_text <- ["shipped", "sha", "done in the PR", "", "   ", "shipped last week", "#"] do
        assert DeliveryReference.parse(free_text) == {:error, :unparseable},
               "expected #{inspect(free_text)} to be unparseable"
      end

      # POSITIVE CONTROL, in the same test on purpose: a `parse/1` that
      # returned `:unparseable` for everything would pass the block above
      # and be useless. These four spellings must parse.
      assert {:ok, %DeliveryReference{kind: :sha, value: "b85a4a96"}} =
               DeliveryReference.parse("b85a4a96")

      assert {:ok, %DeliveryReference{kind: :pr, value: 1018}} = DeliveryReference.parse("#1018")

      assert {:ok, %DeliveryReference{kind: :pr, value: 1018}} =
               DeliveryReference.parse("https://github.com/Startup-Suite/core/pull/1018")

      assert {:ok, %DeliveryReference{kind: :sha, value: "b85a4a96"}} =
               DeliveryReference.parse("https://github.com/Startup-Suite/core/commit/b85a4a96")
    end

    test "a UUID prefix that happens to be all hex PARSES as a sha" do
      # `01a0a552` is the first group of a task UUIDv7 and is also eight
      # valid hex characters, so the 7–40-hex rule admits it. Asserting
      # the way it actually lands rather than the way one might wish:
      # parse/1 cannot tell a short hex word from a short sha, and the
      # discrimination happens in resolve/2, where GitHub answers
      # `:not_found` for a sha no commit has.
      assert {:ok, %DeliveryReference{kind: :sha, value: "01a0a552"}} =
               DeliveryReference.parse("01a0a552")
    end

    test "trims, downcases the sha, and preserves the raw string" do
      assert {:ok, %DeliveryReference{kind: :sha, value: "b85a4a96", raw: "B85A4A96"}} =
               DeliveryReference.parse("  B85A4A96  ")
    end

    test "refuses near-misses rather than scanning for an embedded token" do
      for near_miss <- [
            # six hex chars — under the 7-char floor
            "b85a4a",
            # a hex word inside prose: a scanning parser would accept this
            "merged the deadbeef branch last week",
            "#1018 (merged)",
            "https://github.com/Startup-Suite/core/pull/1018/files",
            "https://gitlab.com/Startup-Suite/core/pull/1018",
            "https://github.com/Startup-Suite/core/issues/1018",
            "#0",
            "#12a"
          ] do
        assert DeliveryReference.parse(near_miss) == {:error, :unparseable},
               "expected #{inspect(near_miss)} to be unparseable"
      end
    end

    test "non-binary input is unparseable rather than a crash" do
      assert DeliveryReference.parse(nil) == {:error, :unparseable}
      assert DeliveryReference.parse(1018) == {:error, :unparseable}
    end
  end

  describe "resolve/2 — pull requests" do
    setup do
      pin_runner(StubRunner)
      :ok
    end

    test "an unmerged PR is :not_merged, and the merged control proves the stub works" do
      pin_responses(%{
        {:pr, 1} => {:ok, %{"state" => "OPEN", "url" => "u", "mergeCommit" => nil}},
        {:pr, 2} => {:ok, %{"state" => "CLOSED", "url" => "u", "mergeCommit" => nil}},
        {:pr, 3} =>
          {:ok,
           %{
             "state" => "MERGED",
             "url" => "https://github.com/Startup-Suite/core/pull/3",
             "mergedAt" => "2026-09-15T00:00:00Z",
             "mergeCommit" => %{"oid" => "b85a4a96b85a4a96b85a4a96b85a4a96b85a4a96"}
           }}
      })

      {:ok, open} = DeliveryReference.parse("#1")
      {:ok, closed} = DeliveryReference.parse("#2")
      {:ok, merged} = DeliveryReference.parse("#3")

      assert DeliveryReference.resolve(open, @repo) == {:error, :not_merged}
      assert DeliveryReference.resolve(closed, @repo) == {:error, :not_merged}

      # POSITIVE CONTROL: without this, the two refusals above are equally
      # consistent with a stub that simply never answers.
      assert {:ok, resolved} = DeliveryReference.resolve(merged, @repo)
      assert resolved["kind"] == "pr"
      assert resolved["value"] == 3
      assert resolved["url"] == "https://github.com/Startup-Suite/core/pull/3"
      assert resolved["merge_commit"] == "b85a4a96b85a4a96b85a4a96b85a4a96b85a4a96"
      assert {:ok, _, _} = DateTime.from_iso8601(resolved["resolved_at"])
    end

    test "a PR GitHub has never heard of is :not_found" do
      pin_responses(%{})
      {:ok, ref} = DeliveryReference.parse("#99999")
      assert DeliveryReference.resolve(ref, @repo) == {:error, :not_found}
    end
  end

  describe "resolve/2 — commits" do
    setup do
      pin_runner(StubRunner)
      :ok
    end

    test "an existing commit resolves with its url" do
      sha = "b85a4a96b85a4a96b85a4a96b85a4a96b85a4a96"

      pin_responses(%{
        {:commit, sha} =>
          {:ok,
           %{"sha" => sha, "html_url" => "https://github.com/Startup-Suite/core/commit/#{sha}"}}
      })

      {:ok, ref} = DeliveryReference.parse(sha)
      assert {:ok, resolved} = DeliveryReference.resolve(ref, @repo)
      assert resolved["kind"] == "sha"
      assert resolved["value"] == sha
      assert resolved["url"] =~ sha
    end

    test "a sha no commit has is :not_found" do
      pin_responses(%{})
      {:ok, ref} = DeliveryReference.parse("deadbeef")
      assert DeliveryReference.resolve(ref, @repo) == {:error, :not_found}
    end
  end

  describe "resolve/2 — unavailability is not absence" do
    test "a server without `gh` reports {:unavailable, msg}, NOT :not_found" do
      pin_runner(GhMissingRunner)

      {:ok, sha_ref} = DeliveryReference.parse("b85a4a96")
      {:ok, pr_ref} = DeliveryReference.parse("#1018")

      for ref <- [sha_ref, pr_ref] do
        assert {:error, {:unavailable, message}} = DeliveryReference.resolve(ref, @repo)
        assert message =~ "gh"
        # The whole point: "I could not check" must not read as
        # "it does not exist".
        refute DeliveryReference.resolve(ref, @repo) == {:error, :not_found}
      end
    end

    test "a project with no usable repo_url is {:unavailable, msg}, not :not_found" do
      pin_runner(StubRunner)
      {:ok, ref} = DeliveryReference.parse("b85a4a96")

      for bad <- [nil, "", "not a repo", "https://gitlab.com/owner/name"] do
        assert {:error, {:unavailable, _}} = DeliveryReference.resolve(ref, bad)
      end
    end
  end

  describe "resolve/2 — a URL naming a different repository is refused" do
    setup do
      pin_runner(StubRunner)

      pin_responses(%{
        {:pr, 3} =>
          {:ok,
           %{
             "state" => "MERGED",
             "mergeCommit" => %{"oid" => "b85a4a96"},
             "url" => "https://github.com/Startup-Suite/core/pull/3"
           }},
        {:commit, "b85a4a96"} => {:ok, %{"sha" => "b85a4a96"}}
      })

      :ok
    end

    test "a foreign PR URL is {:foreign_repo, named, project} — and the SAME number resolves under the project's own slug" do
      {:ok, foreign} = DeliveryReference.parse("https://github.com/someone/else/pull/3")

      assert {:error, {:foreign_repo, "someone/else", "Startup-Suite/core"}} =
               DeliveryReference.resolve(foreign, @repo)

      # POSITIVE CONTROL, and it is the load-bearing half: without it the
      # refusal above is satisfied by a check that refuses every URL. The
      # stub would have answered PR 3 happily — the refusal came from the
      # slug comparison, not from the lookup.
      {:ok, own} = DeliveryReference.parse("#{@repo}/pull/3")
      assert {:ok, %{"kind" => "pr", "value" => 3}} = DeliveryReference.resolve(own, @repo)
    end

    test "a foreign COMMIT URL is refused the same way, and the project's own commit URL is not" do
      {:ok, foreign} = DeliveryReference.parse("https://github.com/someone/else/commit/b85a4a96")

      assert {:error, {:foreign_repo, "someone/else", "Startup-Suite/core"}} =
               DeliveryReference.resolve(foreign, @repo)

      {:ok, own} = DeliveryReference.parse("#{@repo}/commit/b85a4a96")
      assert {:ok, %{"kind" => "sha"}} = DeliveryReference.resolve(own, @repo)
    end

    test "case and `.git` spelling do not manufacture a mismatch" do
      {:ok, ref} = DeliveryReference.parse("https://github.com/startup-suite/CORE/pull/3")

      assert {:ok, _} =
               DeliveryReference.resolve(ref, "https://github.com/Startup-Suite/core.git")
    end

    test "a reference that names NO repository (bare sha, `#n`) is unaffected by the check" do
      # The slug guard must not turn the two commonest spellings into
      # refusals: they name no repository, so there is nothing to compare.
      {:ok, sha} = DeliveryReference.parse("b85a4a96")
      {:ok, hash} = DeliveryReference.parse("#3")

      assert sha.slug == nil
      assert hash.slug == nil
      assert {:ok, _} = DeliveryReference.resolve(sha, @repo)
      assert {:ok, _} = DeliveryReference.resolve(hash, @repo)
    end
  end

  describe "resolve/3 — a merged PR on the task's branch in a sibling repository" do
    setup do
      pin_runner(SiblingStubRunner)
      %{task_id: Ecto.UUID.generate()}
    end

    test "T1: same owner, merged, head task/<id>, not a fork, base = default -> attributed to the sibling repo",
         %{task_id: task_id} do
      pin_sibling(@sibling, sibling_pr(@sibling, task_id))

      assert {:ok, resolved} =
               DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id)

      assert resolved["repo"] == @sibling
      assert resolved["attribution"] == "task_branch"
      assert resolved["head_ref"] == "task/" <> task_id
      assert resolved["base_ref"] == "main"
      assert resolved["kind"] == "pr"
      assert resolved["value"] == 68
      assert resolved["url"] == "https://github.com/#{@sibling}/pull/68"
      assert resolved["merge_commit"] == "c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00"
      assert resolved["merged_at"] == "2026-12-20T10:00:00Z"
      assert {:ok, _, _} = DateTime.from_iso8601(resolved["resolved_at"])

      # It was answered against ITS OWN repository, never the project's.
      assert_received {:runner_call, {:pr, @sibling, 68}}
      assert_received {:runner_call, {:default_branch, @sibling}}
      refute_received {:runner_call, {:pr, "ExampleOrg/app-core", _}}
    end

    test "T2: the same PR with NO task_id keeps the default {:foreign_repo, ...} refusal",
         %{task_id: task_id} do
      pin_sibling(@sibling, sibling_pr(@sibling, task_id))

      assert DeliveryReference.resolve(ref(@sibling), @project) ==
               {:error, {:foreign_repo, @sibling, "ExampleOrg/app-core"}}

      assert DeliveryReference.resolve(ref(@sibling), @project, []) ==
               {:error, {:foreign_repo, @sibling, "ExampleOrg/app-core"}}

      # A task id that is not a full UUID is no task id at all.
      assert DeliveryReference.resolve(ref(@sibling), @project,
               task_id: String.slice(task_id, 0, 8)
             ) == {:error, {:foreign_repo, @sibling, "ExampleOrg/app-core"}}

      refute_received {:runner_call, _}
    end

    test "T3: a different owner is refused with {:foreign_repo, ...} and GitHub is never asked",
         %{task_id: task_id} do
      pin_sibling(@other_owner, sibling_pr(@other_owner, task_id))

      assert DeliveryReference.resolve(ref(@other_owner), @project, task_id: task_id) ==
               {:error, {:foreign_repo, @other_owner, "ExampleOrg/app-core"}}

      refute_received {:runner_call, _}
    end

    test "T4: a different owner the task DECLARES in :sibling_repos resolves", %{task_id: task_id} do
      pin_sibling(@other_owner, sibling_pr(@other_owner, task_id))

      assert {:ok, %{"repo" => @other_owner, "attribution" => "task_branch"}} =
               DeliveryReference.resolve(ref(@other_owner), @project,
                 task_id: task_id,
                 sibling_repos: ["ExampleOrg/app-core", "otherorg/APP-CLOUD"]
               )
    end

    test "T5: an OPEN (or merged-without-timestamp) sibling PR is :not_merged, and the default branch is not read",
         %{task_id: task_id} do
      pin_sibling(
        @sibling,
        sibling_pr(@sibling, task_id, %{"state" => "OPEN", "mergedAt" => nil})
      )

      assert DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id) ==
               {:error, :not_merged}

      pin_sibling(@sibling, sibling_pr(@sibling, task_id, %{"mergedAt" => nil}))

      assert DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id) ==
               {:error, :not_merged}

      refute_received {:runner_call, {:default_branch, _}}
    end

    test "T6: a head branch named after ANOTHER task is foreign_repo_unattributed",
         %{task_id: task_id} do
      other_head = "task/" <> Ecto.UUID.generate()
      pin_sibling(@sibling, sibling_pr(@sibling, task_id, %{"headRefName" => other_head}))

      assert DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id) ==
               {:error, {:foreign_repo_unattributed, @sibling, other_head}}

      refute_received {:runner_call, {:default_branch, _}}
    end

    test "T6b: a head that only STARTS with task/<id>, or upcases it, is foreign_repo_unattributed",
         %{task_id: task_id} do
      # The compare is exact. A prefix match would accept a branch such as
      # task/<id>-followup, which any later branch can be named; GitHub
      # branch names are case-sensitive, so an upcased id is another branch.
      for head <- ["task/" <> task_id <> "-suffix", "task/" <> String.upcase(task_id)] do
        assert head != "task/" <> task_id
        pin_sibling(@sibling, sibling_pr(@sibling, task_id, %{"headRefName" => head}))

        assert DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id) ==
                 {:error, {:foreign_repo_unattributed, @sibling, head}},
               "expected #{inspect(head)} to be refused"
      end

      refute_received {:runner_call, {:default_branch, _}}
    end

    test "T6c: a PR whose own url names another repository (renamed or transferred) is foreign_repo_unattributed",
         %{task_id: task_id} do
      moved = "ExampleOrg/app-cloud-old"

      pin_sibling(
        @sibling,
        sibling_pr(@sibling, task_id, %{"url" => "https://github.com/#{moved}/pull/68"})
      )

      assert DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id) ==
               {:error, {:foreign_repo_unattributed, @sibling, {:url_repo, moved}}}

      refute_received {:runner_call, {:default_branch, _}}

      # POSITIVE CONTROL: the same url in another spelling of the cited repo.
      pin_sibling(
        @sibling,
        sibling_pr(@sibling, task_id, %{
          "url" => "https://github.com/exampleorg/APP-CLOUD/pull/68"
        })
      )

      assert {:ok, %{"attribution" => "task_branch"}} =
               DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id)
    end

    test "T7: a cross-repository (fork) PR is foreign_repo_unattributed :cross_repository",
         %{task_id: task_id} do
      for fork_flag <- [true, nil] do
        pin_sibling(@sibling, sibling_pr(@sibling, task_id, %{"isCrossRepository" => fork_flag}))

        assert DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id) ==
                 {:error, {:foreign_repo_unattributed, @sibling, :cross_repository}}
      end

      refute_received {:runner_call, {:default_branch, _}}
    end

    test "T8: a base branch that is not the default is foreign_repo_unattributed {:base, ...}",
         %{task_id: task_id} do
      pin_sibling(@sibling, sibling_pr(@sibling, task_id, %{"baseRefName" => "release-1"}))

      assert DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id) ==
               {:error, {:foreign_repo_unattributed, @sibling, {:base, "release-1", "main"}}}
    end

    test "T9: an unreadable default branch is {:unavailable, _}, never :ok", %{task_id: task_id} do
      pr = sibling_pr(@sibling, task_id)

      # gh could not answer.
      pin_sibling(@sibling, pr, {:error, {:unavailable, "gh: network unreachable"}})

      assert {:error, {:unavailable, "gh: network unreachable"}} =
               DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id)

      # A runner that does not export the optional callback.
      pin_runner(NoDefaultBranchRunner)

      assert {:error, {:unavailable, message}} =
               DeliveryReference.resolve(ref(@sibling), @project, task_id: task_id)

      assert message =~ "default branch"
    end

    test "T10: a foreign COMMIT URL with a task_id is still {:foreign_repo, ...}",
         %{task_id: task_id} do
      pin_responses(%{{:commit, @sibling, "b85a4a96"} => {:ok, %{"sha" => "b85a4a96"}}})

      assert DeliveryReference.resolve(ref(@sibling, "commit/b85a4a96"), @project,
               task_id: task_id,
               sibling_repos: [@sibling]
             ) == {:error, {:foreign_repo, @sibling, "ExampleOrg/app-core"}}

      refute_received {:runner_call, _}
    end

    test "a same-repo resolution gains \"repo\" with a task_id, and is unchanged without one",
         %{task_id: task_id} do
      pin_responses(%{
        {:pr, "ExampleOrg/app-core", 68} =>
          {:ok, %{"state" => "MERGED", "url" => "u", "mergeCommit" => nil}}
      })

      {:ok, hash} = DeliveryReference.parse("#68")

      assert {:ok, with_task} = DeliveryReference.resolve(hash, @project, task_id: task_id)
      assert with_task["repo"] == "ExampleOrg/app-core"
      refute Map.has_key?(with_task, "attribution")

      assert {:ok, without_task} = DeliveryReference.resolve(hash, @project)
      refute Map.has_key?(without_task, "repo")
    end
  end
end
