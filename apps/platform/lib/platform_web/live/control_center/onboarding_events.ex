defmodule PlatformWeb.ControlCenter.OnboardingEvents do
  @moduledoc """
  Handle_event clauses for onboarding flows: template selection, federate
  submission, import, and general onboarding navigation.
  """
  use PlatformWeb, :verified_routes

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3, push_patch: 2]
  import PlatformWeb.ControlCenter.Helpers, only: [slugify: 1, changeset_error_summary: 1]

  alias Platform.Agents.{Agent, RoleTemplates, WorkspaceBootstrap}
  alias Platform.ExternalAgents
  alias Platform.ExternalAgents.EphemeralCredentials
  alias Platform.Federation
  alias Platform.Repo
  alias Platform.Roles
  alias Platform.Vault
  alias PlatformWeb.ControlCenter.AgentData

  # Onboarding flows that create an ownerless agent, gated like their submit
  # events on :create_ownerless (task 01a1ae4b).
  # Each chooser flow's create path (`Platform.Access.Agents.may_create?/2`).
  @flow_paths %{
    "external" => :external,
    "import" => :import,
    "template" => :template,
    "create" => :custom,
    "federate" => :federate,
    "native" => :native
  }

  # The role templates live in the Agents context (task 01a1b6ad stage 1) so
  # `Platform.Agents.Character` can resolve a class's template without
  # reaching into the web layer.
  @role_templates RoleTemplates.all()

  def role_templates, do: @role_templates

  @doc """
  Delegates to `AgentData.default_external_agent_params/0` — kept here as a
  back-compat shim so other modules that imported this name keep compiling.
  """
  defdelegate default_external_agent_params, to: AgentData

  @doc """
  Handle one Control Center onboarding event, dispatched on the event name.

  Clauses cover the onboarding chooser, the template flow, the federate flow,
  and the External Agent form (change / vault-mode tab / submit). Each event
  that takes params has a permissive trailing clause returning the socket
  unchanged, so a malformed payload is a no-op rather than a crash.

  The reasoning specific to a clause is a comment on that clause: `@doc` is
  per name/arity, so a second one is discarded by the compiler rather than
  appended, and the per-clause notes were previously being dropped silently.
  """
  def handle("open_onboarding_chooser", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_onboarding_chooser, true)
     |> assign(:onboarding_flow, nil)
     |> assign(:selected_template, nil)
     |> assign(:federate_result, nil)
     |> assign(:federate_conflict, nil)
     |> assign(:probe_result, nil)}
  end

  def handle("close_onboarding", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_onboarding_chooser, false)
     |> assign(:onboarding_flow, nil)
     |> assign(:selected_template, nil)
     |> assign(:federate_result, nil)
     |> assign(:federate_conflict, nil)
     |> assign(:probe_result, nil)}
  end

  # The create paths need agents.manage_all (task 01a1ae4b). The chooser shows
  # them locked to members and sends no event; a forged one keeps the chooser
  # open on the locked cards rather than opening a form the member cannot save.
  # Every flow that ends in an agent opens only for someone its create
  # path's gate (`Access.Agents.may_create?/2`) lets through, so a forged
  # choose never opens a form the submit would refuse.
  def handle("choose_onboarding", %{"flow" => flow}, socket)
      when is_map_key(@flow_paths, flow) do
    if Platform.Access.Agents.may_create?(socket.assigns[:access_scope], @flow_paths[flow]) do
      choose_flow(flow, socket)
    else
      {:noreply,
       socket
       |> assign(:show_onboarding_chooser, true)
       |> assign(:onboarding_flow, nil)}
    end
  end

  def handle("choose_onboarding", %{"flow" => flow}, socket), do: choose_flow(flow, socket)

  def handle("select_template", %{"template_id" => template_id}, socket) do
    template = Enum.find(@role_templates, &(&1.id == template_id))

    {:noreply,
     socket
     |> assign(:selected_template, template)
     |> assign(
       :template_form,
       Phoenix.Component.to_form(%{"name" => (template && template.default_name) || ""},
         as: :template
       )
     )}
  end

  def handle("back_to_templates", _params, socket) do
    {:noreply, assign(socket, :selected_template, nil)}
  end

  def handle("create_from_template", %{"template" => %{"name" => name}}, socket) do
    template = socket.assigns.selected_template

    if is_nil(template) do
      {:noreply, put_flash(socket, :error, "No template selected.")}
    else
      name = String.trim(name)
      slug = slugify(name)

      attrs = %{
        slug: slug,
        name: name,
        status: "active",
        model_config: %{
          "primary" => template.suggested_model,
          "fallbacks" => []
        },
        tools_config: %{
          "profile" => template.tool_profile,
          "allow" => template.tools_allow
        },
        metadata: %{
          "template_id" => template.id,
          "system_prompt" => template.system_prompt
        }
      }

      case %Agent{} |> Agent.changeset(attrs) |> Repo.insert() do
        {:ok, agent} ->
          {:noreply,
           socket
           |> put_flash(:info, "Created #{agent.name} from #{template.name} template.")
           |> assign(:show_onboarding_chooser, false)
           |> assign(:onboarding_flow, nil)
           |> assign(:selected_template, nil)
           |> push_patch(to: ~p"/control/#{agent.slug}")}

        {:error, %Ecto.Changeset{} = changeset} ->
          {:noreply,
           socket
           |> assign(:template_form, Phoenix.Component.to_form(%{"name" => name}, as: :template))
           |> put_flash(:error, changeset_error_summary(changeset))}
      end
    end
  end

  def handle("create_from_template", _params, socket), do: {:noreply, socket}

  def handle("submit_federate", %{"federate" => params}, socket) do
    runtime_id = String.trim(params["runtime_id"] || "")
    display_name = String.trim(params["display_name"] || "")
    agent_name = String.trim(params["agent_name"] || "")

    cond do
      runtime_id == "" ->
        {:noreply, put_flash(socket, :error, "Runtime ID is required.")}

      agent_name == "" ->
        {:noreply, put_flash(socket, :error, "Agent name is required.")}

      is_nil(socket.assigns.current_user_id) ->
        {:noreply, put_flash(socket, :error, "You must be logged in.")}

      true ->
        runtime_attrs = %{
          runtime_id: runtime_id,
          display_name: if(display_name == "", do: nil, else: display_name),
          transport: "websocket",
          status: "pending"
        }

        agent_attrs = %{
          slug: slugify(agent_name),
          name: agent_name,
          status: "active",
          runtime_type: "external"
        }

        # One transaction: register, link, activate (task 01a10322 stage 1).
        # A failed link or activation no longer leaves a pending runtime row.
        # "Where it joins" (task 01a23366 stage 5): the roster choice is
        # whitelisted, and an org is passed only when the form offered a
        # picker; `provision_agent_runtime/4` refuses an org the actor is not
        # a member of.
        case Federation.provision_agent_runtime(
               socket.assigns.access_scope,
               agent_attrs,
               runtime_attrs,
               provision_opts(params)
             ) do
          {:ok, agent, _runtime, raw_token} ->
            ws_url = "wss://#{PlatformWeb.Endpoint.host()}/runtime/ws"

            {:noreply,
             socket
             |> assign(:federate_result, %{
               runtime_id: runtime_id,
               token: raw_token,
               ws_url: ws_url,
               agent: agent
             })
             |> assign(:federate_conflict, nil)
             |> put_flash(:info, "Federated agent #{agent.name} created.")}

          {:error, :org_not_permitted} ->
            {:noreply,
             put_flash(socket, :error, "You can't connect an agent in that organisation.")}

          {:error, :adding_restricted} ->
            {:noreply,
             assign(socket, :sheet_refusal, Platform.Access.Agents.add_revoked_message())}

          {:error, %Ecto.Changeset{} = changeset} ->
            {:noreply,
             socket
             |> assign(:federate_conflict, federate_conflict(changeset, runtime_id))
             |> put_flash(:error, federate_error_message(changeset, runtime_id))}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, "Federation failed: #{inspect(reason)}")}
        end
    end
  end

  def handle("submit_federate", _params, socket), do: {:noreply, socket}

  # The org select's phx-change (task 01a23366 stage 5): keep what was typed,
  # and recompute the "Joins N channels now." count for the chosen org.
  def handle("federate_change", %{"federate" => params}, socket) when is_map(params) do
    {:noreply,
     socket
     |> assign(:federate_form, Phoenix.Component.to_form(params, as: :federate))
     |> assign(:federate_join, federate_join(socket, params["org_id"]))}
  end

  def handle("federate_change", _params, socket), do: {:noreply, socket}

  def handle("federate_done", _params, socket) do
    agent = get_in(socket.assigns, [:federate_result, :agent])

    socket =
      socket
      |> assign(:show_onboarding_chooser, false)
      |> assign(:onboarding_flow, nil)
      |> assign(:federate_result, nil)

    if agent do
      {:noreply, push_patch(socket, to: ~p"/control/#{agent.slug}")}
    else
      {:noreply, push_patch(socket, to: ~p"/control")}
    end
  end

  # `phx-change` cycle for the External Agent form. Auto-slugifies the slug
  # from the display name when slug is blank or matches the prior auto-slug,
  # and keeps every other entered value intact (full round-trip through
  # `to_form`). Stage-3 adds vault sub-form fields (`vault_mode`, `vault_key`,
  # `secret`, `save_to_vault`) which round-trip the same way.
  def handle("external_agent_change", %{"external_agent" => params}, socket) do
    prior = current_external_agent_params(socket)

    name_in = String.trim(Map.get(params, "name", ""))
    slug_in = String.trim(Map.get(params, "slug", ""))

    prior_name = String.trim(Map.get(prior, "name", ""))
    prior_slug = String.trim(Map.get(prior, "slug", ""))

    derived =
      cond do
        # User edited the slug directly — respect their value.
        slug_in != prior_slug -> slug_in
        # Slug is blank or was auto-derived from prior name — re-derive.
        slug_in == "" or slug_in == slugify(prior_name) -> slugify(name_in)
        true -> slug_in
      end

    next_params =
      prior
      |> Map.merge(params)
      |> Map.put("slug", derived)
      |> normalize_save_to_vault(params)

    {:noreply,
     assign(socket, :external_agent_form, AgentData.build_external_agent_form(next_params))}
  end

  def handle("external_agent_change", _params, socket), do: {:noreply, socket}

  # Tab toggle in the Vault sub-form. Updates `vault_mode` in the form params
  # without touching any other entered value (no DB hit). Round-trips through
  # `to_form` so subsequent renders pick up the new mode while preserving
  # vault_key / secret / save_to_vault and every other field.
  #
  # This is the regression e2e case B exercises — tabbing back and forth
  # cannot blank inputs the user already filled in.
  def handle("set_vault_mode", %{"mode" => mode}, socket) when mode in ["from_vault", "paste"] do
    next_params =
      socket
      |> current_external_agent_params()
      |> Map.put("vault_mode", mode)

    {:noreply,
     assign(socket, :external_agent_form, AgentData.build_external_agent_form(next_params))}
  end

  def handle("set_vault_mode", _params, socket), do: {:noreply, socket}

  # Submit the External Agent form (stage 4 — full wiring).
  #
  # Pipeline:
  #   1. Build agent attrs from form params (forces `kind: "external"` via
  #      `Platform.ExternalAgents.create_external_agent/1`).
  #   2. On changeset error → re-render form with errors via flash.
  #   3. On insert success → write the credential branch:
  #      * paste + save_to_vault=true → `Platform.Vault.put_inline/2`
  #      * paste + save_to_vault=false → `EphemeralCredentials.put/2`
  #      * from_vault → no write (credential already exists)
  #   4. Run `Platform.ExternalAgents.probe/1`. Failure does NOT roll back —
  #      we keep the agent, assign `:probe_result` with the error, and flash
  #      a warning. The user can re-probe later from agent detail.
  #   5. Close modal + push_patch to the new agent's control-center page.
  def handle("submit_external", %{"external_agent" => params}, socket) do
    attrs = build_external_agent_attrs(params)

    case ExternalAgents.create_external_agent(attrs) do
      {:ok, agent} ->
        :ok = persist_credential(agent, params)
        probe_outcome = ExternalAgents.probe(agent)
        probe_assigns = probe_outcome_to_assigns(probe_outcome)
        role_flash = maybe_assign_role(params, agent)

        socket =
          socket
          |> assign(:probe_result, probe_assigns)
          |> assign(:show_onboarding_chooser, false)
          |> assign(:onboarding_flow, nil)
          |> assign(:selected_template, nil)
          |> assign(:federate_result, nil)
          |> assign(:external_agent_form, AgentData.build_external_agent_form())
          |> probe_outcome_flash(probe_outcome, agent)
          |> apply_role_flash(role_flash)
          |> push_patch(to: ~p"/control/#{agent.slug}")

        {:noreply, socket}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> assign(:external_agent_form, AgentData.build_external_agent_form(params))
         |> put_flash(:error, changeset_error_summary(changeset))}
    end
  end

  def handle("submit_external", _params, socket), do: {:noreply, socket}

  def handle("toggle_import_agent", %{"agent_id" => agent_id}, socket) do
    selected = socket.assigns.import_selected

    selected =
      if MapSet.member?(selected, agent_id),
        do: MapSet.delete(selected, agent_id),
        else: MapSet.put(selected, agent_id)

    {:noreply, assign(socket, :import_selected, selected)}
  end

  def handle("submit_import", _params, socket) do
    selected = socket.assigns.import_selected
    agents = socket.assigns.import_agents

    to_import = Enum.filter(agents, &MapSet.member?(selected, &1.id))

    if to_import == [] do
      {:noreply, put_flash(socket, :error, "Select at least one agent to import.")}
    else
      results =
        Enum.map(to_import, fn configured_agent ->
          case WorkspaceBootstrap.ensure_agent(slug: configured_agent.id) do
            {:ok, agent} -> {:ok, agent}
            {:error, reason} -> {:error, configured_agent.id, reason}
          end
        end)

      imported = Enum.count(results, &match?({:ok, _}, &1))
      last_agent = results |> Enum.filter(&match?({:ok, _}, &1)) |> List.last()

      socket =
        socket
        |> put_flash(:info, "Imported #{imported} agent(s).")
        |> assign(:show_onboarding_chooser, false)
        |> assign(:onboarding_flow, nil)

      case last_agent do
        {:ok, agent} -> {:noreply, push_patch(socket, to: ~p"/control/#{agent.slug}")}
        _ -> {:noreply, push_patch(socket, to: ~p"/control")}
      end
    end
  end

  defp build_external_agent_attrs(params) do
    name = String.trim(Map.get(params, "name", ""))
    slug_in = String.trim(Map.get(params, "slug", ""))
    slug = if slug_in == "", do: slugify(name), else: slugify(slug_in)
    behavior = Map.get(params, "default_behavior", "chat")

    %{
      name: name,
      slug: slug,
      status: "active",
      endpoint_kind: Map.get(params, "endpoint_kind", "openai_compat"),
      base_url: String.trim(Map.get(params, "base_url", "")),
      model: String.trim(Map.get(params, "model", "")),
      vault_key: vault_key_for_attrs(params),
      accepts_chat: truthy?(Map.get(params, "accepts_chat", true)),
      metadata: %{"default_behavior" => behavior}
    }
  end

  # Decision: vault_key on the row is set when:
  #   * vault_mode == "paste" AND save_to_vault is truthy → persist the
  #     pasted key into Vault, store it as the row's vault_key reference.
  #   * vault_mode == "from_vault" → user picked an existing vault slug.
  # Otherwise (ephemeral path) → vault_key stays nil and the secret is
  # written to ETS keyed by the *new* agent's id (handled in
  # persist_credential/2 after the row exists).
  defp vault_key_for_attrs(params) do
    case Map.get(params, "vault_mode", "paste") do
      "from_vault" ->
        case String.trim(Map.get(params, "vault_key", "")) do
          "" -> nil
          key -> key
        end

      "paste" ->
        if truthy?(Map.get(params, "save_to_vault", true)) do
          case String.trim(Map.get(params, "vault_key", "")) do
            "" -> nil
            key -> key
          end
        else
          nil
        end

      _ ->
        nil
    end
  end

  defp persist_credential(agent, params) do
    secret = Map.get(params, "secret", "")
    vault_key = String.trim(Map.get(params, "vault_key", ""))
    mode = Map.get(params, "vault_mode", "paste")
    save? = truthy?(Map.get(params, "save_to_vault", true))

    cond do
      mode == "paste" and save? and vault_key != "" and is_binary(secret) and secret != "" ->
        case Vault.put_inline(vault_key, secret) do
          {:ok, _credential} -> :ok
          # Don't fail the whole submit on a vault write hiccup — surface
          # via probe/agent detail instead. Tests cover the happy path.
          {:error, _changeset} -> :ok
        end

      mode == "paste" and is_binary(secret) and secret != "" ->
        EphemeralCredentials.put(agent.id, secret)

      true ->
        :ok
    end
  end

  defp probe_outcome_to_assigns({:ok, %{latency_ms: latency_ms, model_count: model_count}}) do
    %{status: :ok, latency_ms: latency_ms, model_count: model_count}
  end

  defp probe_outcome_to_assigns({:error, reason}) do
    %{status: :error, reason: reason}
  end

  defp probe_outcome_flash(socket, {:ok, _}, agent) do
    put_flash(socket, :info, "Created #{agent.name} · probe OK.")
  end

  defp probe_outcome_flash(socket, {:error, reason}, agent) do
    # The layout's flash_group only renders :info and :error — there's
    # no :warning channel today. Use :error so the user sees the failure;
    # the wording captures the "saved anyway" softening.
    put_flash(
      socket,
      :error,
      "Probe failed: #{Atom.to_string(reason)}. #{agent.name} saved anyway."
    )
  end

  # Optionally pin the new agent to a role if the form's role_key field
  # carried a value. Returns one of `:noop`, `{:ok, role_key}`, or
  # `{:error, role_key, reason}` so the caller can surface a flash
  # without nesting more conditionals.
  defp maybe_assign_role(params, %Agent{} = agent) do
    case params |> Map.get("role_key", "") |> to_string() |> String.trim() do
      "" ->
        :noop

      role_key ->
        case Roles.assign_role(role_key, agent.id) do
          {:ok, _assignment} ->
            {:ok, role_key}

          {:error, _changeset} ->
            {:error, role_key, :already_assigned}
        end
    end
  end

  defp apply_role_flash(socket, :noop), do: socket

  defp apply_role_flash(socket, {:ok, role_key}) do
    put_flash(socket, :info, "Pinned to role #{role_key}.")
  end

  defp apply_role_flash(socket, {:error, role_key, :already_assigned}) do
    put_flash(
      socket,
      :error,
      "Role #{role_key} is already filled — unassign the current agent in the Roles tab first."
    )
  end

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?("on"), do: true
  defp truthy?(false), do: false
  defp truthy?("false"), do: false
  defp truthy?(nil), do: false
  defp truthy?(_), do: false

  @doc """
  The "Where it joins" data for the federate form (task 01a23366 stage 5):
  the actor's membership orgs (the set `Federation.provision_agent_runtime/4`
  accepts), the chosen one (a requested id only if it is among them, else the
  actor's scope org, else the first), its name, and how many channels the
  default roster would join now (`Federation.roster_channel_count/1`, the
  roster's own options). With no membership there is no org and no count.
  """
  def federate_join(socket, requested_org_id) do
    orgs =
      case socket.assigns[:current_user_id] do
        user_id when is_binary(user_id) ->
          %{id: user_id}
          |> Platform.Tenancy.list_user_memberships()
          |> Enum.map(&%{id: &1.org.id, name: &1.org.name})
          |> Enum.uniq_by(& &1.id)
          |> Enum.sort_by(&String.downcase(&1.name || ""))

        _ ->
          []
      end

    ids = Enum.map(orgs, & &1.id)

    scope_org_id =
      case socket.assigns[:access_scope] do
        %{org: %{id: id}} -> id
        _ -> nil
      end

    org_id =
      cond do
        requested_org_id in ids -> requested_org_id
        scope_org_id in ids -> scope_org_id
        true -> List.first(ids)
      end

    %{
      orgs: orgs,
      org_id: org_id,
      org_name: org_id && Enum.find_value(orgs, &(&1.id == org_id && &1.name)),
      count: org_id && Federation.roster_channel_count(org_id)
    }
  end

  # Only the two roster values are honoured; anything else is the default.
  # The org goes through only when the form sent one (the multi-org picker).
  defp provision_opts(params) do
    roster = if params["roster"] == "none", do: :none, else: :org_channels

    case params["org_id"] do
      org_id when is_binary(org_id) and org_id != "" -> [roster: roster, org_id: org_id]
      _ -> [roster: roster]
    end
  end

  defp choose_flow(flow, socket) do
    socket =
      socket
      |> assign(:show_onboarding_chooser, true)
      |> then(fn socket ->
        case flow do
          "import" ->
            agents =
              case WorkspaceBootstrap.list_configured_agents() do
                {:ok, list} -> list
                {:error, _} -> []
              end

            socket
            |> assign(:onboarding_flow, :import)
            |> assign(:import_agents, agents)
            |> assign(:import_selected, MapSet.new())

          "create" ->
            socket
            |> assign(:onboarding_flow, :create)
            |> assign(:show_create_agent, true)

          "native" ->
            socket
            |> assign(:onboarding_flow, :native)
            |> PlatformWeb.ControlCenter.NativeAgentEvents.open_metered_picker()

          "federate" ->
            socket
            |> assign(:onboarding_flow, :federate)
            |> assign(:federate_join, federate_join(socket, nil))

          "external" ->
            socket
            |> assign(:onboarding_flow, :external)
            |> assign(:external_agent_form, AgentData.build_external_agent_form())
            |> assign(:probe_result, nil)

          _ ->
            assign(socket, :onboarding_flow, String.to_existing_atom(flow))
        end
      end)

    {:noreply, socket}
  end

  defp current_external_agent_params(socket) do
    case socket.assigns[:external_agent_form] do
      %Phoenix.HTML.Form{params: params} when is_map(params) -> params
      _ -> AgentData.default_external_agent_params()
    end
  end

  # When the change event includes any vault sub-form key, the
  # `save_to_vault` checkbox must be respected literally — Phoenix omits
  # unchecked boxes from the form payload. We detect that the user
  # *interacted* with the vault sub-form (by checking for `vault_mode` or
  # `vault_key` in the incoming params) and treat a missing key as
  # explicitly unchecked.
  defp normalize_save_to_vault(merged, raw_params) do
    interacted? =
      Map.has_key?(raw_params, "vault_mode") or Map.has_key?(raw_params, "vault_key") or
        Map.has_key?(raw_params, "secret") or Map.has_key?(raw_params, "save_to_vault")

    cond do
      not interacted? ->
        merged

      Map.has_key?(raw_params, "save_to_vault") ->
        Map.put(merged, "save_to_vault", truthy_checkbox?(raw_params["save_to_vault"]))

      true ->
        Map.put(merged, "save_to_vault", false)
    end
  end

  defp truthy_checkbox?(true), do: true
  defp truthy_checkbox?("true"), do: true
  defp truthy_checkbox?("on"), do: true
  defp truthy_checkbox?(_), do: false

  # A revoked runtime's id is reused by `Federation.register_runtime/2` (task
  # 01a1b34b stage 3), so a unique-constraint error on runtime_id here means a
  # pending, active or suspended runtime still holds it.
  defp federate_error_message(%Ecto.Changeset{} = changeset, runtime_id) do
    if runtime_id_taken?(changeset) do
      "Runtime ID \"#{runtime_id}\" is in use by an active runtime. " <>
        "Revoke that runtime first, then federate again."
    else
      changeset_error_summary(changeset)
    end
  end

  # Task 01a1b84c stage 2: who holds the id, and whether anyone can reach it.
  # The flash above stays as it is; the form renders the pointer to
  # /control/unattached-runtimes from this when the holder is unattached.
  defp federate_conflict(%Ecto.Changeset{} = changeset, runtime_id) do
    if runtime_id_taken?(changeset) do
      holder = Federation.get_runtime_by_runtime_id(runtime_id)
      %{runtime_id: runtime_id, unattached?: Federation.unattached_runtime?(holder)}
    end
  end

  defp runtime_id_taken?(%Ecto.Changeset{errors: errors}) do
    case Keyword.get(errors, :runtime_id) do
      {_msg, opts} when is_list(opts) -> opts[:constraint] == :unique
      _ -> false
    end
  end
end
