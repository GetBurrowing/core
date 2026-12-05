defmodule Platform.Skills.Skill do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  schema "skills" do
    field(:name, :string)
    field(:slug, :string)
    field(:description, :string)
    field(:content, :string)

    # Who keeps the row: nil = written by the org, `"plugin:<name>"` =
    # bundled by a runtime plugin (`Platform.Plugins.BundledSkills`),
    # `"core"` = seeded by core and refreshed (`Platform.Skills`). Not
    # castable: only the plugin sync and core seeding write it, through
    # `insert_all`/`update_all`. `load_in_query: false` keeps every plain
    # `Repo.get`/`get_by`/`all` of `%Skill{}` from selecting it, because
    # migrations older than the column read skills through this schema;
    # owner-aware readers select it explicitly (`Platform.Skills.with_owner/1`).
    # Ownership is bookkeeping for precedence and display, not a security
    # boundary.
    field(:owner, :string, load_in_query: false)

    has_many(:skill_attachments, Platform.Skills.SkillAttachment)

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(skill, attrs) do
    skill
    |> cast(attrs, [:name, :description, :content])
    |> validate_required([:name, :content])
    |> generate_slug()
    |> unique_constraint(:name)
    |> unique_constraint(:slug)
  end

  defp generate_slug(changeset) do
    case get_change(changeset, :name) do
      nil ->
        changeset

      name ->
        slug =
          name
          |> String.downcase()
          |> String.replace(~r/[^a-z0-9\s-]/, "")
          |> String.replace(~r/\s+/, "-")
          |> String.replace(~r/-+/, "-")
          |> String.trim("-")

        put_change(changeset, :slug, slug)
    end
  end
end
