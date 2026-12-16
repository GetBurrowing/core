defmodule Platform.Roles.ExtensionSync do
  @moduledoc """
  Boot sync of the roles, role bundles and prompt templates that registered
  `Platform.Extension` modules contribute (task 01a22de1 stage 4).

  `sync/0` runs once at boot from `Platform.Responsibilities.Registry.init/1`,
  after `Platform.Repo` and before the Registry upserts responsibility rows.
  For every role in `Platform.Extensions.roles/0` it inserts the `roles` row
  and one `role_responsibilities` row per bundle key, and for every
  descriptor in `Platform.Extensions.prompt_templates/0` it inserts the
  template when no row has its slug.

  ## Insert-if-missing, never delete

  Every insert is `on_conflict: :nothing` (or skipped when the slug exists),
  so an operator's edits to a role, a bundle or a template survive every
  boot. Nothing is ever deleted: when an extension leaves the config its rows
  stay, and core stops honouring them instead.
  `Platform.Roles.Role.valid_keys/0` drops the role, so it is neither listed
  nor assignable, and the Router skips any responsibility stamped with a
  `contributed_by` that is no longer registered. Putting the extension back
  restores all of it with the rows the install kept.

  ## The contributor stamp follows the key

  The Registry stamps `metadata["contributed_by"]` on each extension
  responsibility at every boot, and `metadata` is replaced on conflict. A
  renamed extension module therefore re-stamps its rows by responsibility
  key on the next boot; until that boot they carry the old name and do not
  fire.

  With no extension contributing anything, `sync/0` touches the database
  not at all.
  """

  require Logger
  require Ecto.Query

  alias Platform.Extensions
  alias Platform.Orchestration.PromptTemplates
  alias Platform.Repo
  alias Platform.Roles.Role
  alias Platform.Roles.RoleResponsibility

  @doc """
  Insert every contributed role, bundle row and prompt template that is
  missing. Returns `%{roles: n, bundle_rows: n, prompt_templates: n}`, the
  rows inserted by this call.
  """
  @spec sync() :: %{
          roles: non_neg_integer(),
          bundle_rows: non_neg_integer(),
          prompt_templates: non_neg_integer()
        }
  def sync do
    roles = Extensions.roles()
    templates = Extensions.prompt_templates()

    counts = %{
      roles: 0,
      bundle_rows: 0,
      prompt_templates: 0
    }

    counts = Enum.reduce(roles, counts, &sync_role/2)
    counts = Enum.reduce(templates, counts, &sync_template/2)

    if roles != [] or templates != [] do
      Logger.info(
        "[ExtensionSync] roles=#{counts.roles} bundle_rows=#{counts.bundle_rows} " <>
          "prompt_templates=#{counts.prompt_templates} inserted"
      )
    end

    counts
  end

  defp sync_role(role, counts) do
    now = DateTime.utc_now()

    role_inserted =
      insert_missing(
        %Role{
          key: role.key,
          name: role.name,
          description: role.description,
          icon: role.icon,
          inserted_at: now,
          updated_at: now
        },
        :key
      )

    bundle_inserted =
      Map.get(role, :responsibilities, [])
      |> Enum.map(fn key ->
        insert_missing(
          %RoleResponsibility{
            role_key: role.key,
            responsibility_key: key,
            inserted_at: now,
            updated_at: now
          },
          [:role_key, :responsibility_key]
        )
      end)
      |> Enum.sum()

    %{
      counts
      | roles: counts.roles + role_inserted,
        bundle_rows: counts.bundle_rows + bundle_inserted
    }
  end

  # 1 when the row was inserted, 0 when one with its key already existed.
  # `on_conflict: :nothing` returns the struct either way; only an insert
  # reads back a stamped `inserted_at` from the database, so existence is
  # checked first instead.
  defp insert_missing(%schema{} = struct, conflict_target) do
    clauses =
      conflict_target
      |> List.wrap()
      |> Enum.map(&{&1, Map.fetch!(struct, &1)})

    if Repo.exists?(Ecto.Query.where(schema, ^clauses)) do
      0
    else
      Repo.insert!(struct, on_conflict: :nothing, conflict_target: conflict_target)
      1
    end
  end

  defp sync_template(%{slug: slug} = template, counts) when is_binary(slug) do
    if PromptTemplates.get_template_by_slug(slug) do
      counts
    else
      case PromptTemplates.create_template(template) do
        {:ok, _} ->
          %{counts | prompt_templates: counts.prompt_templates + 1}

        {:error, changeset} ->
          Logger.warning(
            "[ExtensionSync] prompt template #{slug} refused: " <>
              inspect(Keyword.keys(changeset.errors))
          )

          counts
      end
    end
  end

  defp sync_template(_template, counts), do: counts
end
