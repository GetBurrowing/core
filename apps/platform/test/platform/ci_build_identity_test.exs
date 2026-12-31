defmodule Platform.CiBuildIdentityTest do
  @moduledoc """
  A drift alarm on the `build-and-push` job in `.github/workflows/ci.yml`
  (task 01a089d5). Like `Platform.CiFirstRunGreenTest`, this reads the
  workflow's TEXT: it detects the `build-args` being edited away, and it
  cannot prove GitHub executed any of it. The execution evidence is e2e
  case (c) of the task: a CI-built image whose `/health` reports the commit
  it was built from.

  The contract pinned here: `apps/platform/Dockerfile` takes `ARG GIT_SHA`
  and writes it to `priv/build_commit`, which `Platform.BuildInfo.commit/0`
  reads. That arg only has a value if every `docker/build-push-action` step
  passes `GIT_SHA=${{ github.sha }}` under `build-args:` (both image
  flavours' Dockerfiles take it, ADR 0055). The job is
  push-only, so `github.sha` is the branch head being built, not a merge
  commit. The step count is pinned so a second build step cannot appear
  without this guard noticing.

  Multi-arch (task 01a0d6ab): `build-and-push` builds the `core` flavour
  (apps/platform/Dockerfile, without modules) as a matrix with one leg per
  architecture, each pushing an untagged image by digest, and
  `publish-manifest` applies the fixed `core-*` tags with `docker buildx
  imagetools create`. The `play` flavour (ADR 0055) is built by
  `build-and-push-play`, amd64 only, and tagged by `tag-play`. The builds run
  beside the tests and no tag exists before all of them are green (task
  01a2ad40). The tags installs follow (`core-edge`,
  `play-edge`, `latest` and the rest) move in `release-tags`, after every
  image (task 01a2accc; scripts/test/release_tags_test.py). The tag sets are asserted as raw literals, one per
  expression, rather than as a set derived from the file: a derived set would
  agree with whatever the workflow says, including a tag that silently
  disappeared.

  GHCR only (task 01a14afe): every image is pushed to `ghcr.io/getburrowing`
  and to no other registry. Docker Hub was a second publish target from task
  01a14a79 until this task; its repositories stay for rollback but receive no
  new tags. Each step's GHCR tag list is compared as a FULL list against its
  own raw literal, so a missing tag fails and so does a stray extra one (a
  membership check alone would pass a widened list). Separately, no tag,
  `-t` argument or `outputs:` name anywhere in the workflow may name
  `docker.io`. Nothing is pulled from Docker Hub either: `Platform.CiNoDockerHubTest`
  pins that every pulled image is a ghcr.io/getburrowing mirror.
  """

  use ExUnit.Case, async: true

  @test_root Path.expand("..", __DIR__)
  @ci_workflow Path.expand("../../../.github/workflows/ci.yml", @test_root)

  setup_all do
    lines = @ci_workflow |> File.read!() |> String.split("\n")
    job = job_body(lines, "build-and-push")
    publish = job_body(lines, "publish-manifest")
    play = job_body(lines, "build-and-push-play")
    tag_play = job_body(lines, "tag-play")

    {:ok,
     job: job,
     publish: publish,
     play: play,
     tag_play: tag_play,
     build_steps: build_steps(job),
     play_steps: build_steps(play)}
  end

  defp build_steps(job) do
    job
    |> step_bodies()
    |> Enum.filter(&(code_only(&1) =~ ~r/docker\/build-push-action/))
  end

  # A job body: from `  <name>:` (job indent, two spaces) to the next line at
  # job indent (`  <word>:` or `  #`). Same slicer as Platform.CiFirstRunGreenTest.
  defp job_body(lines, name) do
    start =
      Enum.find_index(lines, &(&1 == "  #{name}:")) ||
        flunk("no `#{name}:` job in #{@ci_workflow}")

    rest = Enum.drop(lines, start + 1)
    len = Enum.find_index(rest, &Regex.match?(~r/^  (\S|#)/, &1)) || length(rest)
    rest |> Enum.take(len) |> Enum.join("\n")
  end

  # Split a job body into step bodies on `      - name:` (step indent). Text
  # before the first named step (unnamed `- uses:` steps) is dropped; none of
  # those is a build step.
  defp step_bodies(job) do
    job
    |> String.split(~r/^(?=      - name:)/m)
    |> Enum.filter(&String.starts_with?(&1, "      - name:"))
  end

  # Comment-stripped view of a body, so a `#` line that merely mentions the
  # required text cannot satisfy an assertion.
  defp code_only(body) do
    body
    |> String.split("\n")
    |> Enum.reject(&Regex.match?(~r/^\s*#/, &1))
    |> Enum.join("\n")
  end

  # Task 01a2ae17. `github.event.pull_request` is empty outside a pull request,
  # so a push falls back to its own run id: no run on main can be cancelled.
  describe "a newer push" do
    test "cancels the older run of its pull request only, never one on main" do
      code = @ci_workflow |> File.read!() |> code_only()

      blocks = Regex.scan(~r/^( *)concurrency:\n((?:\1  .*\n)+)/m, code)

      assert [["", workflow] | in_jobs] =
               Enum.map(blocks, fn [_, indent, body] -> [indent, body] end),
             "ci.yml has no `concurrency` block for the whole workflow."

      assert workflow ==
               "  group: ci-${{ github.event.pull_request.number || github.run_id }}\n" <>
                 "  cancel-in-progress: true\n"

      # Every occurrence is one of the blocks read here, and no job's group can
      # be the workflow's: that would make a run wait for itself, or cancel it.
      assert length(blocks) == length(Regex.scan(~r/concurrency:/, code))

      for [_indent, body] <- in_jobs do
        assert [_, group] = Regex.run(~r/^\s+group: (.+)$/m, body)
        refute group =~ ~r/^["']?(ci-|\$)/, "a job's group `#{group}` can meet the workflow's."
        assert body =~ "cancel-in-progress: false"
      end
    end
  end

  describe "the build-and-push job" do
    test "is push-only, so github.sha is the commit being built", %{job: job} do
      assert code_only(job) =~ ~r/^    if: github\.event_name == 'push'\s*$/m,
             "`build-and-push` is no longer gated on `github.event_name == 'push'`. " <>
               "On a pull_request event github.sha is a synthetic merge commit, so " <>
               "the baked build_commit would name a commit that exists on no branch."
    end

    test "has exactly one build-push-action step (run once per matrix leg)",
         %{build_steps: steps} do
      assert length(steps) == 1,
             "expected exactly 1 `docker/build-push-action` step in `build-and-push` " <>
               "(the per-arch leg; tags are applied by publish-manifest), found " <>
               "#{length(steps)}. A new build step must carry the GIT_SHA build-arg " <>
               "too; extend this test when adding one."
    end

    test "its matrix builds linux/amd64 and linux/arm64", %{job: job} do
      code = code_only(job)

      for platform <- ["linux/amd64", "linux/arm64"] do
        assert code =~ ~r/^\s+platform: #{Regex.escape(platform)}\s*$/m,
               "`build-and-push` matrix no longer names `platform: #{platform}`. " <>
                 "The Mac install target (task 01a0d6ab) needs a native arm64 image."
      end

      assert code =~ ~r/^\s+platforms: \$\{\{ matrix\.platform \}\}\s*$/m,
             "the build step no longer passes `platforms: ${{ matrix.platform }}`, " <>
               "so every leg would build the runner's default arch."
    end

    test "each leg pushes by digest, untagged", %{build_steps: [step]} do
      code = code_only(step)

      assert code =~
               ~r/^\s+outputs: type=image,"name=ghcr\.io\/getburrowing\/core",push-by-digest=true,name-canonical=true,push=true\s*$/m,
             "the build step no longer pushes by digest to ghcr.io/getburrowing/core " <>
               "alone. A leg that tags directly would overwrite `latest` with a " <>
               "single-arch image; a leg missing the name leaves publish-manifest " <>
               "nothing to stitch; a second name would publish to another registry."

      refute code =~ ~r/^\s+tags:/m,
             "the per-arch build step carries `tags:`; tags belong to publish-manifest only."
    end

    test "every build-push-action step passes GIT_SHA=github.sha as a build-arg",
         %{build_steps: core_steps, play_steps: play_steps} do
      for step <- core_steps ++ play_steps do
        code = code_only(step)
        [name_line | _] = String.split(step, "\n")

        assert code =~ ~r/^\s+build-args: \|\n(\s+.*\n)*?\s+GIT_SHA=\$\{\{ github\.sha \}\}\s*$/m,
               "#{String.trim(name_line)} no longer passes `GIT_SHA=${{ github.sha }}` " <>
                 "under `build-args:`. The Dockerfile then writes `unknown` to " <>
                 "priv/build_commit and /health cannot report which commit is running."
      end
    end

    # Task 01a27828: the agent-host source tree the release was cut with, as a
    # raw literal. Without it the Dockerfile labels the image `unknown` and
    # the host updater cannot name the agent-host image that matches it.
    test "every build-push-action step passes AGENT_HOST_TREE from release_labels.py",
         %{build_steps: core_steps, play_steps: play_steps} do
      assert length(core_steps ++ play_steps) == 2

      for step <- core_steps ++ play_steps do
        [name_line | _] = String.split(step, "\n")

        assert build_args(step) == [
                 "GIT_SHA=${{ github.sha }}",
                 "BURROW_IRREVERSIBLE_MIGRATIONS=${{ steps.release-labels.outputs.irreversible }}",
                 "BURROW_UPDATER_SHA256=${{ steps.release-labels.outputs.updater_sha256 }}",
                 "AGENT_HOST_TREE=${{ steps.release-labels.outputs.agent_host_tree }}",
                 "RUNTIME_PACKAGES=${{ steps.release-labels.outputs.runtime_packages }}"
               ],
               "#{String.trim(name_line)}: unexpected build-args list"
      end
    end
  end

  describe "the publish-manifest job" do
    test "is push-only and needs every test and build-and-push", %{publish: job} do
      code = code_only(job)
      assert code =~ ~r/^    if: github\.event_name == 'push'\s*$/m

      assert code =~
               "    needs: [test, test-with-play, test-with-social, test-with-goals, build-and-push]\n"
    end

    # Raw literals, one per tag expression: the `core` flavour's tag sets
    # (ADR 0055; main: core-<sha>, core-<short sha>; feature branch:
    # core-<branch tag>, core-<sha>, core-<short sha>). Each must appear as a
    # `-t` argument.
    @ghcr_main_tags [
      "ghcr.io/getburrowing/core:core-${{ github.sha }}",
      "ghcr.io/getburrowing/core:core-${{ steps.vars.outputs.short_sha }}"
    ]
    @ghcr_branch_tags [
      "ghcr.io/getburrowing/core:core-${{ steps.vars.outputs.branch_tag }}",
      "ghcr.io/getburrowing/core:core-${{ github.sha }}",
      "ghcr.io/getburrowing/core:core-${{ steps.vars.outputs.short_sha }}"
    ]

    # core and core-edge move in `release-tags`, once every image exists
    # (task 01a2accc).
    test "main publishes core-<sha> and core-<short sha> only", %{publish: job} do
      step = named_step(job, "Create manifest list (main)")
      assert code_only(step) =~ ~r/^\s+if: github\.ref == 'refs\/heads\/main'\s*$/m

      for tag <- @ghcr_main_tags do
        assert code_only(step) =~ ~r/^\s+-t #{Regex.escape(tag)} \\\s*$/m,
               "main manifest step no longer tags `#{tag}`."
      end

      assert all_manifest_tags(step) == @ghcr_main_tags
    end

    test "feature branches publish the core- branch, sha and short sha tags",
         %{publish: job} do
      step = named_step(job, "Create manifest list (feature branch)")
      assert code_only(step) =~ ~r/^\s+if: github\.ref != 'refs\/heads\/main'\s*$/m

      for tag <- @ghcr_branch_tags do
        assert code_only(step) =~ ~r/^\s+-t #{Regex.escape(tag)} \\\s*$/m,
               "feature-branch manifest step no longer tags `#{tag}`."
      end

      assert all_manifest_tags(step) == @ghcr_branch_tags
    end

    test "no -t argument names a registry other than ghcr.io", %{publish: job} do
      for name <- ["Create manifest list (main)", "Create manifest list (feature branch)"] do
        step = named_step(job, name)
        all = all_manifest_tags(step)

        assert all != [], "#{name}: no -t arguments extracted"

        assert length(all) == length(manifest_tags(step, "ghcr.io/")),
               "#{name} tags a ref outside ghcr.io/: #{inspect(all)}"
      end
    end

    test "manifests are stitched from the GHCR digests only", %{publish: job} do
      collect = job |> named_step("Collect digests") |> code_only()

      assert collect =~
               ~s|echo "ghcr_refs=$(printf 'ghcr.io/getburrowing/core@sha256:%s ' *)" >> "$GITHUB_OUTPUT"|

      refute collect =~ ~r/^\s+echo "refs=/m,
             "Collect digests still emits a non-GHCR `refs` output."

      for name <- ["Create manifest list (main)", "Create manifest list (feature branch)"] do
        code = job |> named_step(name) |> code_only()

        assert length(Regex.scan(~r/docker buildx imagetools create/, code)) == 1,
               "#{name}: expected exactly one `imagetools create` (GHCR)"

        assert code =~ ~r/^\s+\$\{\{ steps\.digests\.outputs\.ghcr_refs \}\}\s*$/m
        refute code =~ "steps.digests.outputs.refs"
      end
    end
  end

  describe "the build-and-push-play job" do
    test "neither release flavour receives tags before a real application boot", %{
      job: core,
      play: play
    } do
      for {job, boot_name} <- [
            {core, "Boot packaged core against a fresh database"},
            {play, "Boot packaged Play against a fresh database"}
          ] do
        boot = named_step(job, boot_name)
        assert boot =~ "deployment/release/boot_check.py"

        for build <- build_steps(job) do
          assert build =~ "push-by-digest=true"
          refute build =~ ~r/^\s+tags:/m
        end
      end

      refute core =~ "imagetools create"
      refute play =~ "imagetools create"
    end

    # Task 01a2ad40: the builds start beside the tests, and no tag, fixed or
    # moving, exists before every test is green. release_tags_test.py checks
    # the same for every job that writes a tag.
    test "the builds wait for nothing, the Play tags for every test and the booted digest",
         %{job: core, play: play, tag_play: tag} do
      for job <- [core, play] do
        assert code_only(job) =~ ~r/^    if: github\.event_name == 'push'\s*$/m
        refute code_only(job) =~ ~r/^    needs:/m
      end

      assert code_only(tag) =~ ~r/^    if: github\.event_name == 'push'\s*$/m

      assert code_only(tag) =~
               "    needs: [test, test-with-play, test-with-social, test-with-goals, build-and-push-play]\n"

      assert play =~ "      digest: ${{ steps.play-build.outputs.digest }}\n"

      for name <- ["Tag verified Play (main)", "Tag verified Play (feature branch)"] do
        step = named_step(tag, name)
        assert step =~ "core@${{ needs.build-and-push-play.outputs.digest }}"
        refute step =~ "always()"
      end
    end

    test "builds one untagged Play digest", %{play_steps: steps} do
      assert length(steps) == 1,
             "expected exactly 1 `docker/build-push-action` step in `build-and-push-play`, " <>
               "found #{length(steps)}. A new build step must carry the GIT_SHA build-arg " <>
               "too; extend this test when adding one."
    end

    @ghcr_play_main_tags [
      "ghcr.io/getburrowing/core:play-${{ github.sha }}",
      "ghcr.io/getburrowing/core:play-${{ steps.vars.outputs.short_sha }}",
      "ghcr.io/getburrowing/core:${{ github.sha }}",
      "ghcr.io/getburrowing/core:${{ steps.vars.outputs.short_sha }}"
    ]
    @ghcr_play_branch_tags [
      "ghcr.io/getburrowing/core:play-${{ steps.vars.outputs.branch_tag }}",
      "ghcr.io/getburrowing/core:play-${{ github.sha }}",
      "ghcr.io/getburrowing/core:play-${{ steps.vars.outputs.short_sha }}",
      "ghcr.io/getburrowing/core:${{ steps.vars.outputs.branch_tag }}",
      "ghcr.io/getburrowing/core:${{ github.sha }}",
      "ghcr.io/getburrowing/core:${{ steps.vars.outputs.short_sha }}"
    ]

    # play, play-edge and latest move in `release-tags`; the script's own test
    # (scripts/test/release_tags_test.py) pins that latest is the play image.
    test "main puts the full sha and the short sha on the play image, no moving tag",
         %{tag_play: job} do
      step = named_step(job, "Tag verified Play (main)")
      assert code_only(step) =~ ~r/^\s+if: github\.ref == 'refs\/heads\/main'\s*$/m

      for tag <- @ghcr_play_main_tags do
        assert code_only(step) =~ ~r/^\s+-t #{Regex.escape(tag)} \\\s*$/m,
               "play main build step no longer tags `#{tag}`."
      end

      assert manifest_tags(step, "ghcr.io/") == @ghcr_play_main_tags
      assert all_manifest_tags(step) == @ghcr_play_main_tags
    end

    test "feature branches tag the play image with the branch, sha and short sha",
         %{tag_play: job} do
      step = named_step(job, "Tag verified Play (feature branch)")
      assert code_only(step) =~ ~r/^\s+if: github\.ref != 'refs\/heads\/main'\s*$/m

      for tag <- @ghcr_play_branch_tags do
        assert code_only(step) =~ ~r/^\s+-t #{Regex.escape(tag)} \\\s*$/m,
               "play feature-branch build step no longer tags `#{tag}`."
      end

      assert manifest_tags(step, "ghcr.io/") == @ghcr_play_branch_tags
      assert all_manifest_tags(step) == @ghcr_play_branch_tags
    end
  end

  # Task 01a14dd8 stage 2: the agent-host image is pushed under its burrow
  # name on GHCR, AND under the pre-rename suite-agent-host name (GHCR only
  # since task 01a14afe), because hosts installed before the rename pull that
  # name. A full list, so a dropped legacy tag fails as surely as a missing
  # burrow tag, and so does any tag on another registry.
  describe "the build-and-push-agent-host job" do
    # Since task 01a2accc the build pushes by digest and release_tags.py gives
    # the image its tag, tree-<tree id of services/agent-host>, and in
    # `release-tags` the rest; scripts/test/release_tags_test.py runs it and pins the names.
    # Since task 01a2c931 it builds one leg per architecture (amd64, arm64)
    # and `tag-agent-host` gives the tree tag to the list of both.
    setup do
      lines = @ci_workflow |> File.read!() |> String.split("\n")
      job = job_body(lines, "build-and-push-agent-host")

      {:ok,
       agent_host_job: job,
       tag_job: job_body(lines, "tag-agent-host"),
       step: named_step(job, "Build and push agent-host by digest")}
    end

    test "pushes by digest, and tags only through the release script",
         %{agent_host_job: job, tag_job: tag_job, step: step} do
      assert step =~
               ~s|outputs: type=image,"name=ghcr.io/getburrowing/burrow-agent-host",push-by-digest=true,name-canonical=true,push=true|

      for body <- [job, tag_job] do
        refute code_only(body) =~ ~r/^\s+tags:/m
        refute code_only(body) =~ "imagetools create"
      end

      tag = tag_job |> named_step("Tag agent-host with its tree") |> code_only()
      assert tag =~ ~s|release_tags.py agent-host-tag "$TREE" "${digests[@]}"|
      assert tag =~ ~r/^\s+if: steps\.image\.outputs\.needed == 'true'\s*$/m
      assert code_only(tag_job) =~ ~r/^    needs: build-and-push-agent-host$/m
    end

    test "builds amd64 and arm64 natively, each on its own runner", %{
      agent_host_job: job,
      step: step
    } do
      assert job =~ "            platform: linux/arm64\n            runner: ubuntu-24.04-arm\n"
      assert job =~ "            platform: linux/amd64\n            runner: ubuntu-latest\n"
      assert code_only(job) =~ ~r/^    runs-on: \$\{\{ matrix\.runner \}\}$/m
      assert code_only(step) =~ ~r/^\s+platforms: \$\{\{ matrix\.platform \}\}$/m
    end

    test "builds whenever this tree's image is missing, whatever the push changed",
         %{agent_host_job: job, step: step} do
      asks = job |> named_step("Is this tree's image missing?") |> code_only()
      assert asks =~ ~r/^\s+id: image\s*$/m
      assert asks =~ ~s|release_tags.py agent-host-needed "$TREE" >> "$GITHUB_OUTPUT"|
      # The slice runs on into the next, unnamed `- uses:` step.
      refute asks |> String.split("\n      - uses:") |> hd() =~ ~r/^\s+if:/m
      refute code_only(job) =~ "github.event.before"

      for name <- [
            "Typecheck and unit-test the agent host",
            "Build and push agent-host by digest"
          ] do
        assert job |> named_step(name) |> code_only() =~
                 ~r/^\s+if: steps\.image\.outputs\.needed == 'true'\s*$/m
      end

      steps = step_bodies(job)

      assert Enum.find_index(steps, &(&1 =~ "agent-host-needed")) <
               Enum.find_index(steps, &(&1 == step))
    end

    test "builds with AGENT_HOST_TREE from a step that reads the tree from git",
         %{agent_host_job: job, step: step} do
      assert build_args(step) == ["AGENT_HOST_TREE=${{ steps.tree.outputs.tree }}"]

      tree = job |> named_step("Agent-host tree") |> code_only()
      assert tree =~ ~r/^\s+id: tree\s*$/m
      assert tree =~ ~s|tree="$(git rev-parse HEAD:services/agent-host)"|
      assert tree =~ ~s|echo "tree=$tree" >> "$GITHUB_OUTPUT"|

      steps = step_bodies(job)

      tree_index =
        Enum.find_index(steps, &String.starts_with?(&1, "      - name: Agent-host tree\n"))

      build_index = Enum.find_index(steps, &(&1 == step))
      assert tree_index < build_index
    end
  end

  # Task 01a14afe: Docker Hub is no longer a publish target. No image ref the
  # workflow PUBLISHES (a `-t` argument, a `tags:` list entry or an
  # `outputs:` name) may name docker.io. Pulls are covered separately by
  # `Platform.CiNoDockerHubTest`.
  describe "no Docker Hub publish refs" do
    test "no -t, tags: entry or outputs: name in ci.yml names docker.io" do
      refs = published_refs(File.read!(@ci_workflow))

      assert Enum.any?(refs, &String.starts_with?(&1, "ghcr.io/getburrowing/")),
             "the extractor found no GHCR refs, so it cannot see any ref: #{inspect(refs)}"

      assert Enum.filter(refs, &(&1 =~ ~r/docker\.io/)) == []
    end

    test "positive control: the same extractor finds a planted docker.io ref in each form" do
      planted = """
          steps:
            - name: Build
              with:
                outputs: type=image,"name=docker.io/acme/suite-core,ghcr.io/getburrowing/core",push=true
                tags: |
                  docker.io/acme/suite-core:play
                  ghcr.io/getburrowing/core:play
            - name: Manifest
              run: |
                docker buildx imagetools create \\
                  -t docker.io/acme/suite-core:core \\
                  ${{ steps.digests.outputs.ghcr_refs }}
      """

      hub = planted |> published_refs() |> Enum.filter(&(&1 =~ ~r/docker\.io/))

      assert hub == [
               "docker.io/acme/suite-core",
               "docker.io/acme/suite-core:play",
               "docker.io/acme/suite-core:core"
             ]
    end
  end

  # Every ref a step publishes, in file order: each `outputs: type=image,"name=a,b"`
  # name, each `tags: |` list entry, and each `-t <ref> \\` argument.
  # Comment lines are dropped first.
  defp published_refs(text) do
    code = code_only(text)

    outputs =
      ~r/^\s+outputs: type=image,"name=([^"]+)"/m
      |> Regex.scan(code)
      |> Enum.flat_map(fn [_, names] -> String.split(names, ",") end)

    tags =
      ~r/^( +)tags: \|\n((?:\1  .*\n?)+)/m
      |> Regex.scan(code)
      |> Enum.flat_map(fn [_, _, block] ->
        block |> String.split("\n", trim: true) |> Enum.map(&String.trim/1)
      end)

    dash_t =
      ~r/^\s+-t (.+?) \\\s*$/m
      |> Regex.scan(code)
      |> Enum.map(&List.last/1)

    outputs ++ tags ++ dash_t
  end

  defp named_step(job, name) do
    job
    |> step_bodies()
    |> Enum.find(&String.starts_with?(&1, "      - name: #{name}\n")) ||
      flunk("no step named `#{name}`")
  end

  # Every `-t <ref>` argument in a manifest step whose ref starts with
  # `prefix`, in file order. Compared as a full list, so a stray extra tag on
  # any registry fails as surely as a missing one.
  defp manifest_tags(step, prefix) do
    step |> all_manifest_tags() |> Enum.filter(&String.starts_with?(&1, prefix))
  end

  # Every `-t <ref> \\` argument, whole: refs contain `${{ ... }}` with
  # spaces, so the ref runs to the line-continuation backslash.
  defp all_manifest_tags(step) do
    ~r/^\s+-t (.+?) \\\s*$/m
    |> Regex.scan(code_only(step))
    |> Enum.map(&List.last/1)
  end

  # Every entry of a step's `build-args: |` list, in file order. Compared as a
  # FULL list against a raw literal, so a dropped arg fails and so does a stray one.
  defp build_args(step) do
    [_, block] = String.split(code_only(step), ~r/^\s+build-args: \|\n/m, parts: 2)

    block
    |> String.split("\n")
    |> Enum.take_while(&String.starts_with?(&1, "            "))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end
end
