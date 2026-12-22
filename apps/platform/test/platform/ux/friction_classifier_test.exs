defmodule Platform.Ux.FrictionClassifierTest do
  @moduledoc """
  `Platform.Ux.FrictionClassifier.set/1` and `clear/0` (task 01a29fec
  stage 2): the operator setter for the `"ux.friction_classify"` override.
  It resolves a slug or an id, and refuses BEFORE writing anything unless
  the agent is external with a resolvable model endpoint.

  async: false — writes the global responsibility_overrides table.
  """
  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Agents.Agent
  alias Platform.Repo
  alias Platform.Roles
  alias Platform.Roles.ResponsibilityOverride
  alias Platform.Ux.FrictionClassifier

  setup do
    Roles.clear_override("ux.friction_classify")
    :ok
  end

  defp external!(attrs \\ %{}) do
    %Agent{}
    |> Agent.changeset(
      Map.merge(
        %{
          slug: "fc-external-#{System.unique_integer([:positive])}",
          name: "Classifier",
          status: "active",
          kind: "external",
          runtime_type: "external",
          endpoint_kind: "openai_compat",
          base_url: "http://classifier.test:9",
          model: "fw-classifier-model"
        },
        attrs
      )
    )
    |> Repo.insert!()
  end

  defp native! do
    %Agent{}
    |> Agent.changeset(%{
      slug: "fc-native-#{System.unique_integer([:positive])}",
      name: "Native",
      status: "active",
      kind: "native"
    })
    |> Repo.insert!()
  end

  # The changeset requires a model on an external agent, so the stored
  # endpoint-less row is written with `Ecto.Changeset.change/2`, which skips
  # validation: a real row whose `ModelRoute.endpoint/1` fails.
  defp external_without_model! do
    external!() |> Ecto.Changeset.change(model: nil) |> Repo.update!()
  end

  defp override_rows do
    Repo.all(
      from(o in ResponsibilityOverride, where: o.responsibility_key == "ux.friction_classify")
    )
  end

  describe "set/1 stores the override" do
    test "by slug" do
      agent = external!()
      assert {:ok, %Agent{id: id}} = FrictionClassifier.set(agent.slug)
      assert id == agent.id
      assert [%{agent_id: ^id}] = override_rows()
      assert Roles.assignee_for("ux.friction_classify").id == agent.id
    end

    test "a 16-character slug is a slug, not a raw UUID" do
      agent = external!(%{slug: "fc-sixteen-chars"})
      assert byte_size(agent.slug) == 16
      assert {:ok, %Agent{id: id}} = FrictionClassifier.set(agent.slug)
      assert id == agent.id
    end

    test "by id" do
      agent = external!()
      assert {:ok, %Agent{id: id}} = FrictionClassifier.set(agent.id)
      assert id == agent.id
      assert [%{agent_id: ^id}] = override_rows()
      assert Roles.assignee_for("ux.friction_classify").id == agent.id
    end

    test "clear/0 removes it" do
      {:ok, _} = FrictionClassifier.set(external!().id)
      assert :ok = FrictionClassifier.clear()
      assert override_rows() == []
      assert Roles.assignee_for("ux.friction_classify") == nil
    end
  end

  describe "set/1 refuses before writing" do
    test "a native agent is :not_external" do
      assert FrictionClassifier.set(native!().slug) == {:error, :not_external}
      assert override_rows() == []
    end

    test "an unknown slug is :not_found" do
      assert FrictionClassifier.set("no-such-classifier-slug") == {:error, :not_found}
      assert override_rows() == []
    end

    test "an unknown UUID is :not_found" do
      assert FrictionClassifier.set(Ecto.UUID.generate()) == {:error, :not_found}
      assert override_rows() == []
    end

    test "an external agent with no model is :no_endpoint" do
      assert FrictionClassifier.set(external_without_model!().id) == {:error, :no_endpoint}
      assert override_rows() == []
    end

    test "a refused set leaves an existing setting untouched" do
      good = external!()
      {:ok, _} = FrictionClassifier.set(good.id)

      assert FrictionClassifier.set(native!().id) == {:error, :not_external}
      assert [%{agent_id: agent_id}] = override_rows()
      assert agent_id == good.id
    end
  end
end
