defmodule PlatformWeb.SocialTodayTab do
  @moduledoc "Studio work for the currently visible, enabled profiles."
  use PlatformWeb.SocialTab

  alias Platform.Social.Studio
  alias Platform.Social
  alias PlatformWeb.SocialScope

  @impl true
  def enabled?, do: true

  @impl true
  def all_brands?, do: true

  @impl true
  def init(socket) do
    socket
    |> assign(:studio_today_posts, [])
    |> assign(:studio_today_clips, [])
    |> assign(:studio_results, [])
    |> assign(:studio_goals, [])
    |> assign(:studio_pitches, [])
    |> assign(:studio_trends, %{current: nil, previous: nil})
    |> assign(:studio_trend_source_status, nil)
    |> assign(:studio_trend_message, nil)
    |> assign(:studio_saved_trends, MapSet.new())
    |> assign(:studio_trend_filter, "all")
    |> assign(:studio_trend_configuration, trend_configuration())
    |> assign(:studio_profile_accessible?, false)
    |> assign(:studio_loaded_profile_ids, MapSet.new())
    |> assign(:studio_post_detail, nil)
    |> assign(:studio_post_error, nil)
    |> assign(:studio_post_message, nil)
    |> assign(:studio_action_status_sequence, 0)
    |> assign(:studio_recovery_open, false)
    |> assign(:studio_recovery_page, 0)
    |> assign(:studio_plan_time, "")
    |> assign(:studio_edit_text, "")
    |> assign(:studio_edit_account, nil)
    |> assign(:studio_change_reason, "")
  end

  @impl true
  def events,
    do:
      ~w(studio_open_post studio_discard_post studio_recovery_open studio_recovery_page studio_restore_post studio_approve_post studio_revoke_post studio_submit_post studio_plan_post studio_cancel_plan studio_save_post studio_request_changes studio_accept_clip studio_trend_to_idea studio_trend_filter studio_trends_refresh)

  @impl true
  def load(socket) do
    profiles = visible_scope_profiles(socket)

    accounts_by_profile =
      Map.new(profiles, fn profile ->
        {profile.id,
         Social.list_accounts(profile.org_id, profile_id: profile.id, include_archived: true)}
      end)

    accounts_by_id =
      accounts_by_profile |> Map.values() |> List.flatten() |> Map.new(&{&1.id, &1})

    posts =
      profiles
      |> Enum.flat_map(fn profile ->
        case Studio.list_posts(profile.org_id, profile.id) do
          {:ok, posts} ->
            for post <- posts,
                account = Map.get(accounts_by_id, post.account_id),
                not is_nil(account) do
              %{
                post: post,
                profile: profile,
                account: account,
                title: Platform.Social.PostPresentation.title(post, account),
                agent_drafted: false
              }
            end

          _ ->
            []
        end
      end)
      |> mark_agent_drafted()

    clips = Enum.flat_map(profiles, &clip_items(&1, socket.assigns.user, posts))

    goals =
      Enum.flat_map(profiles, fn profile ->
        accounts_by_profile
        |> Map.fetch!(profile.id)
        |> Enum.reject(& &1.archived_at)
        |> Enum.flat_map(fn account ->
          case Social.Results.weekly_progress(account) do
            nil -> []
            progress -> [%{account: account, profile: profile, progress: progress}]
          end
        end)
      end)

    pitches = idea_pitches(profiles)

    socket
    |> SocialScope.assign_profiles(SocialScope.visible_profiles(socket))
    |> assign(:studio_today_posts, posts)
    |> assign(:studio_today_clips, clips)
    |> assign(
      :studio_results,
      Social.Results.by_idea(profiles, 7)
      |> Enum.filter(fn row ->
        Enum.any?(row.metrics, fn {_key, value} -> not is_nil(value) end)
      end)
      |> Enum.take(5)
    )
    |> assign(:studio_goals, goals)
    |> assign(:studio_pitches, pitches)
    |> assign(:studio_trend_configuration, trend_configuration())
    |> assign(:studio_saved_trends, saved_trends(socket, profiles))
    |> assign(
      :studio_trends,
      if(profiles == [],
        do: %{current: nil, previous: nil},
        else: Social.Trends.latest("wikimedia_pageviews")
      )
    )
    |> assign(
      :studio_trend_source_status,
      if(profiles == [], do: nil, else: Social.Trends.source_status("wikimedia_pageviews"))
    )
    |> assign(:studio_profile_accessible?, profiles != [])
    |> assign(:studio_loaded_profile_ids, MapSet.new(profiles, & &1.id))
    |> assign(:studio_post_detail, nil)
  end

  @impl true
  def on_select(socket) do
    socket = refresh_authorization(socket)
    assign(socket, :studio_pitches, idea_pitches(visible_scope_profiles(socket)))
  end

  defp visible_scope_profiles(socket) do
    profiles = SocialScope.visible_profiles(socket)

    profiles =
      case socket.assigns.scope do
        :all -> profiles
        {:profile, %{id: id}} -> Enum.filter(profiles, &(&1.id == id))
        _ -> []
      end

    Enum.filter(profiles, &accessible?(socket, &1))
  end

  # Refresh the ideas slice without resetting the post editor or its draft.
  defp idea_pitches(profiles) do
    profiles
    |> Enum.flat_map(fn profile ->
      Social.Ideas.list({:tenant, profile.org_id}, profile.id)
      |> Enum.filter(&(!is_nil(&1.created_by_agent_id)))
      |> Enum.map(&%{idea: &1, profile: profile})
    end)
    |> then(fn items ->
      ideas = Enum.map(items, & &1.idea)
      votes = Social.IdeaVotes.summaries(ideas)
      posts = Social.Ideas.posts_by_idea(Enum.map(ideas, & &1.id))

      Enum.sort_by(items, fn item ->
        count = votes[item.idea.id].vote_count

        shortlisted? =
          Social.IdeaVotes.stage(Map.get(posts, item.idea.id, []), count) == "shortlisted"

        {if(shortlisted?, do: 0, else: 1), Social.IdeaVotes.order_key(item.idea, count)}
      end)
    end)
    |> Enum.take(5)
  end

  # Revalidate cached material without resetting an authorised user's open form.
  def refresh_authorization(socket) do
    profiles = SocialScope.visible_profiles(socket)
    socket = SocialScope.refresh_studio_tabs(socket, profiles)
    has_today? = Enum.any?(socket.assigns.tabs, &(&1.key == "today"))

    allowed =
      profiles
      |> Enum.filter(&accessible?(socket, &1))
      |> MapSet.new(& &1.id)

    allowed =
      case socket.assigns.scope do
        {:profile, %{id: id}} -> MapSet.intersection(allowed, MapSet.new([id]))
        :all -> allowed
        _ -> MapSet.new()
      end

    keep = fn item -> MapSet.member?(allowed, item.profile.id) end
    detail = socket.assigns.studio_post_detail

    socket =
      if has_today? and not MapSet.subset?(allowed, socket.assigns.studio_loaded_profile_ids) do
        socket |> load() |> assign(:studio_post_detail, detail)
      else
        socket
      end

    socket
    |> SocialScope.assign_profiles(profiles)
    |> assign(:studio_trend_configuration, trend_configuration())
    |> assign(:studio_today_posts, Enum.filter(socket.assigns.studio_today_posts, keep))
    |> assign(:studio_today_clips, Enum.filter(socket.assigns.studio_today_clips, keep))
    |> assign(:studio_goals, Enum.filter(socket.assigns.studio_goals, keep))
    |> assign(:studio_pitches, Enum.filter(socket.assigns.studio_pitches, keep))
    |> assign(
      :studio_results,
      Enum.filter(socket.assigns.studio_results, &MapSet.member?(allowed, &1.profile_id))
    )
    |> assign(:studio_post_detail, if(detail && keep.(detail), do: detail, else: nil))
    |> assign(:studio_profile_accessible?, MapSet.size(allowed) > 0)
    |> assign(
      :studio_trends,
      if(MapSet.size(allowed) == 0,
        do: %{current: nil, previous: nil},
        else: socket.assigns.studio_trends
      )
    )
    |> assign(
      :studio_trend_source_status,
      if(MapSet.size(allowed) == 0, do: nil, else: socket.assigns.studio_trend_source_status)
    )
    |> assign(:studio_loaded_profile_ids, allowed)
  end

  @impl true
  def handle_event("studio_trend_filter", %{"filter" => filter}, socket)
      when filter in ["all", "ai"] do
    {:noreply, socket |> refresh_authorization() |> assign(:studio_trend_filter, filter)}
  end

  def handle_event("studio_trends_refresh", _, socket) do
    socket = refresh_authorization(socket)

    if socket.assigns.studio_profile_accessible? do
      profiles = SocialScope.visible_profiles(socket) |> Enum.filter(&accessible?(socket, &1))

      {:noreply,
       socket
       |> assign(:studio_trends, Social.Trends.latest("wikimedia_pageviews"))
       |> assign(:studio_trend_source_status, Social.Trends.source_status("wikimedia_pageviews"))
       |> assign(:studio_saved_trends, saved_trends(socket, profiles))
       |> PlatformWeb.SocialAccountTicker.load()}
    else
      {:noreply, socket}
    end
  end

  def handle_event(
        "studio_trend_to_idea",
        %{"id" => id, "snapshot_id" => snapshot_id, "profile_id" => rendered_profile_id},
        socket
      ) do
    socket = refresh_authorization(socket)

    case {socket.assigns.scope, socket.assigns.user} do
      {{:profile, %{id: ^rendered_profile_id} = profile}, %{id: user_id}} ->
        case Social.Trends.turn_into_idea(
               profile.org_id,
               profile.id,
               "wikimedia_pageviews",
               id,
               user_id,
               snapshot_id
             ) do
          {:ok, _idea} ->
            {:noreply,
             socket
             |> assign(:studio_trend_message, "Idea saved.")
             |> assign(:studio_saved_trends, MapSet.put(socket.assigns.studio_saved_trends, id))}

          {:error, _} ->
            {:noreply,
             assign(
               socket,
               :studio_trend_message,
               "Could not save this idea. Refresh and try again."
             )}
        end

      _ ->
        {:noreply, assign(socket, :studio_trend_message, "Choose a brand to save an idea.")}
    end
  end

  def handle_event("studio_trend_to_idea", _, socket),
    do:
      {:noreply,
       socket
       |> refresh_authorization()
       |> assign(:studio_trend_message, "Choose a brand to save an idea.")}

  def handle_event("studio_open_post", %{"id" => id}, socket) do
    socket = load(socket)
    detail = detail(socket, id)

    {:noreply,
     socket
     |> SocialScope.select_tab("today")
     |> assign(:studio_post_detail, detail)
     |> assign(:studio_edit_text, if(detail, do: detail.post.body || "", else: ""))
     |> assign(:studio_edit_account, if(detail, do: detail.post.account_id, else: nil))
     |> assign(:studio_post_error, nil)
     |> assign(:studio_post_message, nil)
     |> focus_detail(detail)}
  end

  def handle_event("studio_recovery_open", _params, socket) do
    {:noreply,
     socket
     |> refresh_authorization()
     |> assign(:studio_recovery_open, true)
     |> assign(:studio_recovery_page, 0)}
  end

  def handle_event("studio_recovery_page", %{"direction" => direction}, socket)
      when direction in ["previous", "next"] do
    delta = if direction == "next", do: 1, else: -1

    {:noreply,
     socket
     |> refresh_authorization()
     |> assign(:studio_recovery_page, max(0, socket.assigns.studio_recovery_page + delta))}
  end

  def handle_event("studio_discard_post", _params, socket) do
    with %{post: post, profile: profile} <- socket.assigns.studio_post_detail,
         true <- current_profile?(socket, profile.id),
         %{id: user_id} <- socket.assigns.user,
         {:ok, _} <-
           Studio.discard_draft(profile.org_id, post.id, user_id, %{
             state_rev: post.state_rev,
             version: post.version
           }) do
      {:noreply,
       socket
       |> load()
       |> update(:studio_action_status_sequence, &(&1 + 1))
       |> assign(:studio_post_message, "Draft discarded. It is retained in Discarded drafts.")}
    else
      _ ->
        {:noreply,
         failed_action(
           socket,
           :studio_post_error,
           "The draft could not be discarded. Refresh and try again."
         )}
    end
  end

  def handle_event(
        "studio_restore_post",
        %{"id" => id, "rev" => rev, "version" => version},
        socket
      )
      when is_binary(id) and is_binary(rev) and is_binary(version) do
    with {:profile, %{id: profile_id, org_id: org_id}} <- socket.assigns.scope,
         true <- current_profile?(socket, profile_id),
         %{id: user_id} <- socket.assigns.user,
         {state_rev, ""} <- Integer.parse(rev),
         {version, ""} <- Integer.parse(version),
         {:ok, items} <-
           Studio.list_discarded_drafts(
             org_id,
             profile_id,
             user_id,
             socket.assigns.studio_recovery_page
           ),
         true <- Enum.any?(items, &(&1.post.id == id and &1.can_restore?)),
         {:ok, _} <-
           Studio.restore_draft(org_id, id, user_id, %{state_rev: state_rev, version: version}) do
      {:noreply,
       socket
       |> load()
       |> update(:studio_action_status_sequence, &(&1 + 1))
       |> assign(:studio_post_message, "Draft restored.")}
    else
      _ ->
        {:noreply,
         socket
         |> refresh_authorization()
         |> assign(:studio_post_error, "The draft could not be restored. Refresh and try again.")}
    end
  end

  def handle_event("studio_approve_post", _params, socket) do
    with %{post: post, profile: profile} <- socket.assigns.studio_post_detail,
         true <- current_profile?(socket, profile.id),
         %{id: user_id} <- socket.assigns.user,
         {:ok, %{post: updated}} <-
           Studio.approve_version(profile.org_id, post.id, user_id, %{
             version: post.version,
             state_rev: post.state_rev,
             fingerprint: Platform.Social.Approvals.content_fingerprint(post)
           }) do
      socket = load(socket)
      detail = detail(socket, updated.id)

      {:noreply,
       socket
       |> assign(:studio_post_detail, detail)
       |> assign(:studio_post_error, nil)
       |> assign(:studio_post_message, nil)}
    else
      _ ->
        socket =
          case socket.assigns.studio_post_detail do
            %{profile: profile} ->
              if current_profile?(socket, profile.id) do
                assign(
                  socket,
                  :studio_post_error,
                  "This post could not be approved. Refresh it and try again."
                )
              else
                refresh_scope(socket)
              end

            _ ->
              socket
          end

        {:noreply, socket}
    end
  end

  def handle_event("studio_submit_post", _params, socket) do
    with %{post: post, profile: profile} <- socket.assigns.studio_post_detail,
         true <- current_profile?(socket, profile.id),
         %{id: user_id} <- socket.assigns.user,
         {:ok, updated} <-
           Studio.resubmit(profile.org_id, post.id, user_id, %{
             version: post.version,
             state_rev: post.state_rev
           }) do
      socket = load(socket)
      detail = detail(socket, updated.id)

      {:noreply,
       socket
       |> assign(:studio_post_detail, detail)
       |> assign(:studio_post_error, nil)
       |> assign(:studio_post_message, nil)}
    else
      _ ->
        {:noreply,
         failed_action(
           socket,
           :studio_post_error,
           "This post could not be submitted. Refresh it and try again."
         )}
    end
  end

  def handle_event("studio_revoke_post", _params, socket) do
    with %{post: post, profile: profile, receipts: receipts} <- socket.assigns.studio_post_detail,
         true <- current_profile?(socket, profile.id),
         %{id: user_id} <- socket.assigns.user,
         %{id: receipt_id} <- Enum.find(receipts, &(&1.state == "current")),
         {:ok, updated} <-
           Studio.revoke_approval(profile.org_id, post.id, user_id, %{
             version: post.version,
             state_rev: post.state_rev,
             approval_id: receipt_id
           }) do
      {:noreply, show_updated(socket, updated)}
    else
      _ ->
        {:noreply,
         failed_action(
           socket,
           :studio_post_error,
           "Approval could not be revoked. Refresh and try again."
         )}
    end
  end

  def handle_event("studio_plan_post", %{"planned_at" => text}, socket) do
    socket = assign(socket, :studio_plan_time, text)

    with %{post: post, profile: profile} <- socket.assigns.studio_post_detail,
         true <- current_profile?(socket, profile.id),
         %{id: user_id} <- socket.assigns.user,
         {:ok, naive} <- parse_local_time(text),
         {:ok, local} <- DateTime.from_naive(naive, profile.timezone, Tzdata.TimeZoneDatabase),
         {:ok, utc} <- DateTime.shift_zone(local, "Etc/UTC", Tzdata.TimeZoneDatabase),
         {:ok, %{post: updated}} <-
           Studio.plan_post(
             profile.org_id,
             post.id,
             user_id,
             %{version: post.version, state_rev: post.state_rev},
             utc
           ) do
      {:noreply, show_updated(socket, updated)}
    else
      _ ->
        {:noreply,
         failed_action(
           socket,
           :studio_post_error,
           "The plan could not be saved. Check the time and current approval."
         )}
    end
  end

  def handle_event("studio_cancel_plan", _params, socket) do
    with %{post: post, profile: profile} <- socket.assigns.studio_post_detail,
         true <- current_profile?(socket, profile.id),
         %{id: user_id} <- socket.assigns.user,
         {:ok, updated} <-
           Studio.cancel_plan(profile.org_id, post.id, user_id, %{
             version: post.version,
             state_rev: post.state_rev
           }) do
      {:noreply, show_updated(socket, updated)}
    else
      _ ->
        {:noreply,
         failed_action(
           socket,
           :studio_post_error,
           "The plan could not be cancelled. Refresh and try again."
         )}
    end
  end

  def handle_event("studio_save_post", %{"body" => body} = params, socket) do
    account_id = Map.get(params, "account_id")

    socket =
      socket
      |> assign(:studio_edit_text, body)
      |> assign(:studio_edit_account, account_id)
      |> assign(:studio_post_message, nil)

    attrs = if account_id, do: %{body: body, account_id: account_id}, else: %{body: body}

    with %{post: post, profile: profile} <- socket.assigns.studio_post_detail,
         true <- current_profile?(socket, profile.id),
         %{id: user_id} <- socket.assigns.user,
         {:ok, %{post: updated}} <-
           Studio.save_version(profile.org_id, post.id, user_id, attrs, %{
             version: post.version,
             state_rev: post.state_rev
           }) do
      {:noreply, show_updated(socket, updated)}
    else
      {:error, :no_changes} ->
        {:noreply,
         socket
         |> assign(:studio_post_error, nil)
         |> assign(:studio_post_message, "No changes to save.")}

      _ ->
        {:noreply,
         failed_action(
           socket,
           :studio_post_error,
           "Your changes were not saved. Refresh the post and try again."
         )}
    end
  end

  def handle_event("studio_request_changes", %{"reason" => reason}, socket) do
    socket = assign(socket, :studio_change_reason, reason)

    with %{post: post, profile: profile} <- socket.assigns.studio_post_detail,
         true <- current_profile?(socket, profile.id),
         %{id: user_id} <- socket.assigns.user,
         {:ok, updated} <-
           Studio.request_changes(
             profile.org_id,
             post.id,
             user_id,
             %{
               version: post.version,
               state_rev: post.state_rev
             },
             reason
           ) do
      {:noreply, show_updated(socket, updated)}
    else
      _ ->
        {:noreply,
         failed_action(
           socket,
           :studio_post_error,
           "Changes could not be requested. Check the reason and try again."
         )}
    end
  end

  def handle_event(
        "studio_accept_clip",
        %{"clip_id" => id, "render_id" => render_id, "account_id" => account_id},
        socket
      ) do
    item = Enum.find(socket.assigns.studio_today_clips, &(&1.clip.id == id))

    with %{profile: profile} <- item,
         true <- current_profile?(socket, profile.id),
         %{id: user_id} <- socket.assigns.user,
         {:ok, %{posts: posts}} <-
           Studio.accept_render(profile.org_id, id, user_id, %{
             render_id: render_id,
             account_ids: [account_id]
           }) do
      socket = load(socket)
      detail = detail(socket, hd(posts).id)

      {:noreply,
       socket
       |> assign(:studio_post_detail, detail)
       |> assign(:studio_edit_text, if(detail, do: detail.post.body || "", else: ""))
       |> assign(:studio_edit_account, if(detail, do: detail.post.account_id, else: nil))
       |> assign(:studio_post_error, nil)
       |> assign(:studio_post_message, nil)
       |> focus_detail(detail)}
    else
      _ ->
        socket =
          if item && not current_profile?(socket, item.profile.id) do
            refresh_scope(socket)
          else
            assign(
              socket,
              :studio_post_error,
              "The clip could not be prepared. Check the account and try again."
            )
          end

        {:noreply, socket}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_info(:studio_clips_imported, socket), do: {:noreply, load(socket)}

  def handle_info(:studio_scope_recheck, %{assigns: %{scope: {:profile, %{id: id}}}} = socket) do
    {:noreply, if(current_profile?(socket, id), do: socket, else: refresh_scope(socket))}
  end

  def handle_info(_, _socket), do: :unhandled

  defp show_updated(socket, updated) do
    socket = load(socket)
    detail = detail(socket, updated.id)

    socket
    |> assign(:studio_post_detail, detail)
    |> assign(:studio_edit_text, if(detail, do: detail.post.body || "", else: ""))
    |> assign(:studio_edit_account, if(detail, do: detail.post.account_id, else: nil))
    |> assign(:studio_post_error, nil)
    |> assign(:studio_post_message, nil)
  end

  defp focus_detail(socket, nil), do: socket

  defp focus_detail(socket, %{post: post}),
    do: Phoenix.LiveView.push_event(socket, "studio:focus_detail", %{id: post.id})

  defp parse_local_time(<<_::binary-size(16)>> = text),
    do: NaiveDateTime.from_iso8601(text <> ":00")

  defp parse_local_time(text), do: NaiveDateTime.from_iso8601(text)

  defp detail(socket, id) do
    case Enum.find(socket.assigns.studio_today_posts, &(&1.post.id == id)) do
      nil -> nil
      %{post: post, profile: profile} -> post_item(post, profile, socket.assigns.user)
    end
  end

  defp recovery_actor(%{actor_kind: "human", actor_id: actor_id}) do
    case Platform.Accounts.get_user(actor_id) do
      nil -> "Former user"
      user -> user_name(user)
    end
  end

  defp recovery_actor(%{actor_kind: "agent"}), do: "Agent"
  defp recovery_actor(_), do: "System"

  defp post_item(post, profile, user) do
    account = Social.get_account(profile.org_id, post.account_id)

    can_approve? =
      account != nil and is_nil(account.archived_at) and user != nil and
        Social.post_approver_check(profile.org_id, profile, account, user.id) == :ok

    receipts =
      case Studio.list_approvals(profile.org_id, post.id) do
        {:ok, rows} -> rows
        _ -> []
      end

    can_cancel? =
      account != nil and user != nil and
        Social.post_rejecter_check(profile.org_id, profile, account, user.id) == :ok

    current_receipt = Enum.find(receipts, &(&1.state == "current"))

    needs_refresh? =
      post.status in ["approved", "planned"] and account != nil and
        (is_nil(current_receipt) or
           Social.post_approver_check(
             profile.org_id,
             profile,
             account,
             current_receipt.approved_by_user_id
           ) != :ok)

    destinations =
      Social.list_accounts(profile.org_id, profile_id: profile.id)
      |> Enum.filter(
        &(user && Social.post_approver_check(profile.org_id, profile, &1, user.id) == :ok)
      )

    history = Platform.Social.PostEvents.list_for_post(post.id)

    user_ids =
      Enum.map(receipts, & &1.approved_by_user_id) ++
        for(event <- history, event.actor_kind == "human", do: event.actor_id)

    users = Platform.Accounts.get_users_map(user_ids, include_archived: true)
    agents = Social.drafting_agent_options(profile.org_id) |> Map.new(&{&1.id, &1.name})

    receipt_accounts =
      Map.new(receipts, fn receipt ->
        account = Social.get_account(profile.org_id, receipt.account_id)
        {receipt.account_id, account_label(account)}
      end)

    %{
      post: post,
      profile: profile,
      account: account,
      can_approve?: can_approve?,
      can_cancel?: can_cancel?,
      needs_refresh?: needs_refresh?,
      receipts: receipts,
      history: history,
      users: users,
      agents: agents,
      receipt_accounts: receipt_accounts,
      destinations: destinations,
      video: detail_video(post, profile, user)
    }
  end

  # The review panel plays the post's first media file when that file is a
  # video in the profile's own project and org, whether or not the post came
  # from a clip render (agent drafts carry media_file_ids and no
  # clip_render_id). The decision is the stored file's content type, not the
  # post's origin. Delivery still goes through /files/blob/:id and its own
  # access checks; this only decides what to render.
  #
  # Social access does not imply file access: a viewer who may see the post but
  # is denied `files.read` on the project gets `:no_access` (a line of text, no
  # player whose source would 404). `nil` means no video to show.
  defp detail_video(%{media_file_ids: [id | _]}, profile, user) when is_binary(id) do
    case Platform.Files.get_file(id) do
      %{deleted_at: nil, project_id: project_id, content_type: "video/" <> _} = file
      when is_binary(project_id) and project_id == profile.project_id ->
        cond do
          not Platform.Social.OrgFiles.in_org?(file, profile.org_id) -> nil
          viewer_reads_files?(user, project_id) -> {:play, id}
          true -> :no_access
        end

      _ ->
        nil
    end
  end

  defp detail_video(_post, _profile, _user), do: nil

  # The same RBAC decision the blob route applies (`files.read` on the
  # file's project); a missing viewer reads nothing.
  defp viewer_reads_files?(nil, _project_id), do: false

  defp viewer_reads_files?(user, project_id) do
    user
    |> Platform.Access.Scope.for_user()
    |> Platform.Access.check("files.read", {:project, project_id})
    |> Kernel.==(:ok)
  end

  # A thumbnail uses the same project/org and files.read boundary as the
  # review player. Never turn an external metadata URL into a viewer request.
  defp post_thumbnail(post, profile, user) do
    cover = readable_thumbnail_file(post.cover_file_id, profile, user)
    media = Enum.map(post.media_file_ids || [], &readable_thumbnail_file(&1, profile, user))

    cond do
      image_file?(cover) and cover.content_type in Social.Cover.image_types() ->
        {:image, cover.id}

      file = Enum.find(media, &video_file?/1) ->
        {:video, file.id}

      file = Enum.find(media, &image_file?/1) ->
        {:image, file.id}

      true ->
        nil
    end
  end

  defp readable_thumbnail_file(id, profile, user) when is_binary(id) do
    with %{deleted_at: nil, project_id: project_id} = file <- Platform.Files.get_file(id),
         true <- is_binary(project_id) and project_id == profile.project_id,
         true <- Social.OrgFiles.in_org?(file, profile.org_id),
         true <- viewer_reads_files?(user, project_id) do
      file
    else
      _ -> nil
    end
  end

  defp readable_thumbnail_file(_, _, _), do: nil

  defp image_file?(%{content_type: type})
       when type in ~w(image/jpeg image/png image/gif image/webp), do: true

  defp image_file?(_), do: false
  defp video_file?(%{content_type: "video/" <> _}), do: true
  defp video_file?(_), do: false

  # An agent-created draft says so on its card (the `created` event's actor)
  # until a person submits it: only a post still in `draft` carries the label.
  defp mark_agent_drafted(items) do
    by_post = items |> Enum.map(& &1.post.id) |> Social.PostEvents.created_by_agents()

    Enum.map(items, fn item ->
      %{item | agent_drafted: Map.has_key?(by_post, item.post.id) and item.post.status == "draft"}
    end)
  end

  # The review panel's own check, from the post's history.
  defp agent_drafted?(%{post: %{status: "draft"}, history: history}),
    do: Enum.any?(history, &(&1.action == "created" and &1.actor_kind == "agent"))

  defp agent_drafted?(_detail), do: false

  defp account_label(nil), do: "Former account"

  defp account_label(account),
    do: Enum.join(Enum.reject([account.platform, account.handle], &is_nil/1), " · ")

  defp post_context(account, profile) do
    [Platform.Social.Approvals.platform_label(account.platform), account.handle, profile.name]
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.join(" · ")
  end

  defp actor_label("human", id, detail), do: user_name(Map.get(detail.users, id))
  defp actor_label("agent", id, detail), do: Map.get(detail.agents, id, "Agent")
  defp actor_label(_, _, _), do: "System"

  defp readable(value) when is_binary(value),
    do: value |> String.replace("_", " ") |> String.capitalize()

  defp readable(_), do: "Unknown"

  defp clip_items(profile, user, posts) do
    accounts =
      Social.list_accounts(profile.org_id, profile_id: profile.id)
      |> Enum.filter(
        &(user && Social.post_approver_check(profile.org_id, profile, &1, user.id) == :ok)
      )

    profile.org_id
    |> Social.list_clips(profile_id: profile.id, flow: "studio")
    |> Enum.filter(&(&1.review_status == "pending" and is_nil(&1.removed_at)))
    |> Enum.flat_map(fn clip ->
      case Social.ClipVersions.recent(profile.org_id, profile.id, clip.id) do
        {:ok, [_ | _] = renders} ->
          render = hd(renders)

          reserved =
            if user do
              case Studio.discarded_render_reservations(
                     profile.org_id,
                     profile.id,
                     user.id,
                     render.id
                   ) do
                {:ok, rows} ->
                  rows
                  |> Enum.flat_map(&[&1.account_id, &1.accepted_account_id])
                  |> Enum.reject(&is_nil/1)
                  |> MapSet.new()

                _ ->
                  nil
              end
            else
              nil
            end

          prepared =
            posts
            |> Enum.filter(&(&1.profile.id == profile.id and &1.post.clip_render_id == render.id))
            |> Enum.map(fn item ->
              %{
                post: item.post,
                account: account_label(Social.get_account(profile.org_id, item.post.account_id))
              }
            end)

          [
            %{
              clip: clip,
              profile: profile,
              renders: renders,
              accounts:
                if(reserved,
                  do: Enum.reject(accounts, &MapSet.member?(reserved, &1.id)),
                  else: []
                ),
              discarded_accounts:
                if(reserved,
                  do: Enum.filter(accounts, &MapSet.member?(reserved, &1.id)),
                  else: []
                ),
              prepared: prepared
            }
          ]

        _ ->
          []
      end
    end)
  end

  defp current_profile?(socket, profile_id) do
    allowed_scope? =
      case socket.assigns.scope do
        :all -> true
        {:profile, %{id: id}} -> id == profile_id
        _ -> false
      end

    allowed_scope? and
      Enum.any?(
        SocialScope.visible_profiles(socket),
        &(&1.id == profile_id and accessible?(socket, &1))
      )
  end

  defp failed_action(socket, key, message) do
    socket = assign(socket, :studio_post_message, nil)

    case socket.assigns.studio_post_detail do
      %{profile: profile} ->
        cond do
          not current_profile?(socket, profile.id) ->
            refresh_scope(socket)

          not match?(
            {:ok, _},
            Studio.get_post(profile.org_id, socket.assigns.studio_post_detail.post.id)
          ) ->
            socket |> load() |> assign(key, "This draft is no longer available.")

          true ->
            assign(socket, key, message)
        end

      _ ->
        assign(socket, key, message)
    end
  end

  defp accessible?(%{assigns: %{user: %{id: user_id}}}, profile) do
    profile.studio_enabled == true and Studio.require_social_use(user_id, profile) == :ok
  end

  defp accessible?(_, _), do: false

  defp refresh_scope(%{assigns: %{scope: :all}} = socket), do: SocialScope.select_all(socket)

  defp refresh_scope(%{assigns: %{scope: {:profile, %{id: id}}}} = socket) do
    profile = Enum.find(SocialScope.visible_profiles(socket), &(&1.id == id))
    SocialScope.load_profile(socket, profile)
  end

  defp refresh_scope(socket), do: socket

  @doc "The authorized work shown on Today, shared with Queue's count."
  def work_items(assigns) do
    allowed =
      %{assigns: assigns}
      |> visible_scope_profiles()
      |> MapSet.new(& &1.id)

    visible? = fn item -> MapSet.member?(allowed, item.profile.id) end

    %{
      posts:
        Enum.filter(assigns.studio_today_posts, fn item ->
          visible?.(item) and item.post.status in ~w(draft needs_approval approved)
        end),
      clips: Enum.filter(assigns.studio_today_clips, visible?)
    }
  end

  # One row per authorized brand with legacy Queue posts waiting. Reads only
  # the shell's `@profiles` / `@legacy_counts` / `@quality_counts`, which
  # `SocialScope.assign_profiles/2` fills from the viewer's own profiles.
  defp legacy_queue_rows(assigns) do
    profiles = Map.get(assigns, :profiles) || []

    selected =
      case assigns.scope do
        {:profile, %{id: id}} -> Enum.filter(profiles, &(&1.id == id))
        :all -> profiles
        _ -> []
      end

    for profile <- selected,
        quality = SocialScope.count(Map.get(assigns, :quality_counts, %{}), profile),
        approval = SocialScope.count(Map.get(assigns, :legacy_counts, %{}), profile),
        parts =
          Enum.reject(
            [
              quality > 0 && "#{quality} waiting for quality review",
              approval > 0 && "#{approval} waiting for approval"
            ],
            &(&1 == false)
          ),
        parts != [] do
      %{profile: profile, text: Enum.join(parts, " · ")}
    end
  end

  @impl true
  def pane(assigns) do
    user = fresh_user(%{assigns: assigns})
    work = assigns.studio_work_items

    discarded =
      case {assigns.studio_recovery_open, assigns.scope, user} do
        {true, {:profile, %{id: id, org_id: org_id} = profile}, %{id: user_id}} ->
          case Studio.list_discarded_drafts(org_id, id, user_id, assigns.studio_recovery_page) do
            {:ok, items} -> Enum.map(items, &Map.put(&1, :profile, profile))
            _ -> []
          end

        _ ->
          []
      end

    assigns =
      assigns
      |> assign(:studio_discarded, discarded)
      |> assign(:studio_work_posts, work.posts)
      |> assign(:studio_work_clips, work.clips)
      |> assign(:studio_work_count, length(work.posts) + length(work.clips))
      |> assign(:legacy_queue_rows, legacy_queue_rows(assigns))
      |> assign(
        :studio_post_thumbnails,
        Map.new(work.posts, fn item ->
          {item.post.id, post_thumbnail(item.post, item.profile, user)}
        end)
      )
      |> assign(
        :studio_clip_videos,
        Map.new(work.clips, fn item ->
          {item.clip.id,
           detail_video(%{media_file_ids: [hd(item.renders).file_id]}, item.profile, user)}
        end)
      )

    ~H"""
    <section data-role="social-studio-today" class="space-y-4">
      <h1 class="text-2xl font-semibold">Today</h1>
      <div class="grid gap-5 xl:grid-cols-[minmax(0,1fr)_minmax(0,1.2fr)_minmax(0,1fr)]">
        <section class="min-w-0 self-start space-y-3 rounded-box border border-base-content/25 bg-base-100 p-4">
          <h2 class="text-lg font-semibold">Prepare and review ({@studio_work_count})</h2>
          <p
            :for={row <- @legacy_queue_rows}
            data-role="today-queue-waiting"
            data-profile-id={row.profile.id}
            class="text-sm"
          >
            <span :if={@scope == :all} class="font-medium">{row.profile.name}: </span>
            {row.text}
            <span data-role="today-queue-open" class="whitespace-nowrap">
              ·
              <a
                href={"/m/social?" <> URI.encode_query(%{"profile" => row.profile.id, "tab" => "queue"})}
                class="link inline-flex min-h-[44px] items-center"
              >
                Open Queue
              </a>
            </span>
          </p>
          <button
            :if={match?({:profile, %{id: _}}, @scope)}
            type="button"
            class="link inline-flex min-h-[44px] items-center"
            phx-click="studio_recovery_open"
            data-role="studio-recovery-open"
          >
            Discarded drafts
          </button>
          <p :if={@scope == :all}>Choose a brand to view its discarded drafts.</p>
          <section :if={@studio_recovery_open} aria-label="Discarded drafts" class="space-y-2">
            <p :if={@studio_discarded == []}>No recoverable drafts in this profile.</p>
            <button
              :if={@studio_recovery_page > 0}
              type="button"
              phx-click="studio_recovery_page"
              phx-value-direction="previous"
            >
              Previous
            </button>
            <div
              :for={item <- @studio_discarded}
              data-role="studio-discarded"
              data-post-id={item.post.id}
            >
              <p data-role="studio-recovery-title" class="font-semibold">
                {Platform.Social.PostPresentation.title(item.post, item.account)}
              </p>
              <p data-role="studio-recovery-context">{post_context(item.account, item.profile)}</p>
              <p>{item.post.body || "Untitled post"}</p>
              <ul aria-label="Draft history">
                <li :for={event <- item.history} class="text-sm text-subtle">
                  {String.replace(event.action, "_", " ")} · {Calendar.strftime(
                    event.inserted_at,
                    "%Y-%m-%d %H:%M UTC"
                  )} · {recovery_actor(event)}
                </li>
              </ul>
              <p :if={item.restore_reason == :account_archived}>
                Restore unavailable while the account is archived.
              </p>
              <p :if={item.restore_reason == :approver_required}>
                Restore requires the account's authorized approver.
              </p>
              <button
                :if={item.can_restore?}
                type="button"
                class="btn btn-ghost min-h-[44px]"
                phx-click="studio_restore_post"
                phx-value-id={item.post.id}
                phx-value-rev={item.post.state_rev}
                phx-value-version={item.post.version}
                data-role="studio-restore"
                data-post-id={item.post.id}
              >
                Restore draft
              </button>
            </div>
            <button
              :if={length(@studio_discarded) == 20}
              type="button"
              phx-click="studio_recovery_page"
              phx-value-direction="next"
            >
              Next
            </button>
          </section>
          <p
            :if={@studio_work_count == 0 and @legacy_queue_rows == []}
            class="text-subtle"
          >
            Nothing to prepare or review yet.
          </p>
          <p :if={@studio_post_error && is_nil(@studio_post_detail)} role="alert">
            {@studio_post_error}
          </p>
          <p
            :if={@studio_post_message && is_nil(@studio_post_detail)}
            id={"studio-action-status-#{@studio_action_status_sequence}"}
            data-role="studio-action-status"
            role="status"
            tabindex="-1"
            phx-mounted={Phoenix.LiveView.JS.focus()}
          >
            {@studio_post_message}
          </p>
          <section
            :for={item <- @studio_work_clips}
            data-role="studio-clip"
            data-clip-id={item.clip.id}
            class="rounded-box border border-base-content/20 bg-base-200/30 p-4 space-y-2"
          >
            <h2 class="font-semibold">
              {item.clip.title || item.clip.external_ref || "Imported clip"}
            </h2>
            <div
              :if={match?({:play, _}, @studio_clip_videos[item.clip.id])}
              id={"studio-clip-player-#{item.clip.id}-#{hd(item.renders).id}"}
              phx-hook="ChatClip"
              phx-update="ignore"
            >
              <div
                data-role="clip-frame"
                class="aspect-video max-h-[60vh] w-full overflow-hidden rounded bg-base-200"
              >
                <video
                  controls
                  playsinline
                  preload="metadata"
                  src={"/files/blob/#{hd(item.renders).file_id}#t=0.1"}
                  class="block size-full"
                >
                </video>
              </div>
              <p
                data-role="clip-fallback"
                role="status"
                class="hidden items-center rounded bg-base-200 p-3 text-sm"
              >
                Video unavailable.
              </p>
            </div>
            <p :if={!match?({:play, _}, @studio_clip_videos[item.clip.id])} role="status">
              Video unavailable.
            </p>
            <p :for={prepared <- item.prepared}>
              Post prepared for {prepared.account} ·
              <button
                type="button"
                class="link"
                phx-click="studio_open_post"
                phx-value-id={prepared.post.id}
              >
                Open post
              </button>
            </p>
            <p :for={account <- item.discarded_accounts} data-role="studio-clip-discarded">
              Discarded for {account_label(account)} · restore from Discarded drafts
            </p>
            <form id={"studio-clip-#{item.clip.id}"} phx-submit="studio_accept_clip" class="space-y-2">
              <input type="hidden" name="clip_id" value={item.clip.id} />
              <input type="hidden" name="render_id" value={hd(item.renders).id} />
              <p>Version {hd(item.renders).rev}</p>
              <label>
                Account
                <select name="account_id" class="select">
                  <option value="">Choose an account</option>
                  <option :for={account <- item.accounts} value={account.id}>
                    {account.platform} · {account.handle || "Account"}
                  </option>
                </select>
              </label>
              <button type="submit" class="btn btn-primary" disabled={item.accounts == []}>
                Prepare or open post
              </button>
            </form>
          </section>
          <div
            :for={item <- @studio_work_posts}
            data-role="studio-post"
            data-post-id={item.post.id}
            class="rounded-box border border-base-content/20 bg-base-200/30 p-3"
          >
            <button
              type="button"
              phx-click="studio_open_post"
              phx-value-id={item.post.id}
              data-role="studio-post-open"
              data-post-id={item.post.id}
              class="flex w-full items-start gap-3 text-left"
            >
              <span
                :if={@studio_post_thumbnails[item.post.id]}
                id={"studio-post-thumbnail-#{item.post.id}-#{elem(@studio_post_thumbnails[item.post.id], 1)}"}
                phx-hook="SocialThumbnail"
                phx-update="ignore"
                data-role="studio-post-thumbnail"
                aria-hidden="true"
                class="block h-32 w-[72px] shrink-0 overflow-hidden rounded bg-base-200"
              >
                <img
                  :if={match?({:image, _}, @studio_post_thumbnails[item.post.id])}
                  src={"/files/blob/#{elem(@studio_post_thumbnails[item.post.id], 1)}"}
                  alt=""
                  loading="lazy"
                  class="size-full object-cover"
                />
                <video
                  :if={match?({:video, _}, @studio_post_thumbnails[item.post.id])}
                  src={"/files/blob/#{elem(@studio_post_thumbnails[item.post.id], 1)}#t=0.1"}
                  preload="metadata"
                  muted
                  playsinline
                  tabindex="-1"
                  class="size-full object-cover"
                >
                </video>
              </span>
              <span class="min-w-0 space-y-1">
                <span
                  data-role="studio-post-title"
                  class="block break-words font-semibold leading-snug"
                >
                  {item.title}
                </span>
                <span data-role="studio-post-context" class="block text-sm text-subtle">
                  {post_context(item.account, item.profile)}
                </span>
                <span
                  :if={item.agent_drafted}
                  class="block text-sm text-subtle"
                  data-role="studio-agent-drafted"
                >
                  Drafted by an agent · not reviewed
                </span>
              </span>
            </button>
          </div>
        </section>
        <div class="min-w-0 space-y-3">
          <section
            class="rounded-box border border-base-content/25 bg-base-100 p-4"
            data-role="studio-results"
          >
            <h2 class="text-lg font-semibold">Results · last 7 days</h2>
            <p :if={@studio_results == []}>No measured results yet.</p>
            <p :for={item <- @studio_results}>
              {item.title || "Untitled post"} · views {item.metrics.views || "unavailable"}
            </p>
            <div :for={item <- @studio_goals} data-role="studio-weekly-goal">
              {item.profile.name} · {item.account.platform} · {item.progress.published} / {item.progress.goal} published this week
            </div>
            <p :if={@studio_goals == []}>No weekly goals set.</p>
          </section>
          <section
            :if={is_nil(@studio_post_detail)}
            class="rounded-box border border-base-content/25 bg-base-100 p-4"
          >
            <p class="text-subtle">Select a post to review its content and history.</p>
          </section>
          <section
            :if={@studio_post_detail}
            id={"studio-post-detail-#{@studio_post_detail.post.id}"}
            data-post-id={@studio_post_detail.post.id}
            phx-hook="StudioPostFocus"
            tabindex="-1"
            data-role="studio-post-detail"
            class="scroll-mt-4 rounded-box border border-base-content/25 bg-base-100 p-4"
          >
            <h2 class="text-lg font-semibold">Post review</h2>
            <p
              :if={agent_drafted?(@studio_post_detail)}
              class="text-sm text-subtle"
              data-role="studio-detail-agent-drafted"
            >
              Drafted by an agent · not reviewed
            </p>
            <p>{@studio_post_detail.post.body}</p>
            <%= case @studio_post_detail.video do %>
              <% {:play, file_id} -> %>
                <video
                  controls
                  preload="metadata"
                  class="max-h-96 w-full"
                  data-role="studio-detail-video"
                  src={"/files/blob/#{file_id}"}
                >
                </video>
              <% :no_access -> %>
                <p class="text-sm text-subtle" data-role="studio-detail-video-no-access">
                  Media unavailable
                </p>
              <% nil -> %>
            <% end %>
            <p :if={@studio_post_detail.account}>
              {@studio_post_detail.account.handle || @studio_post_detail.account.platform}
            </p>
            <p
              :if={@studio_post_detail.account && @studio_post_detail.account.archived_at}
              role="status"
            >
              This account is archived. Choose an available destination and save to retarget the post.
            </p>
            <p>
              Version {@studio_post_detail.post.version} · {case @studio_post_detail.post.status do
                "approved" -> "Approved"
                "planned" -> "Planned in Burrow"
                other -> readable(other)
              end}
            </p>
            <details :if={@studio_post_detail.history != []}>
              <summary>History</summary>
              <p :for={event <- @studio_post_detail.history} data-role="studio-history">
                {readable(event.action)} · {actor_label(
                  event.actor_kind,
                  event.actor_id,
                  @studio_post_detail
                )} · version {event.post_version} · {Calendar.strftime(
                  event.inserted_at,
                  "%Y-%m-%d %H:%M UTC"
                )}
                <span :if={event.note}>{event.note}</span>
              </p>
            </details>
            <div :for={receipt <- @studio_post_detail.receipts} data-role="studio-receipt">
              Approval for version {receipt.version} · {readable(receipt.state)} · {user_name(
                Map.get(@studio_post_detail.users, receipt.approved_by_user_id)
              )} · {Map.get(@studio_post_detail.receipt_accounts, receipt.account_id)} · {Calendar.strftime(
                receipt.approved_at,
                "%Y-%m-%d %H:%M UTC"
              )}
            </div>
            <button
              :if={
                @studio_post_detail.can_approve? and
                  Enum.any?(@studio_post_detail.receipts, &(&1.state == "current")) and
                  @studio_post_detail.post.status in ["approved", "planned"]
              }
              type="button"
              phx-click="studio_revoke_post"
              data-role="studio-revoke"
              class="btn btn-ghost"
            >
              Revoke approval
            </button>
            <form
              :if={
                @studio_post_detail.can_approve? or
                  (@studio_post_detail.account && @studio_post_detail.account.archived_at &&
                     @studio_post_detail.can_cancel?)
              }
              id="studio-edit-form"
              phx-submit="studio_save_post"
              class="space-y-2"
            >
              <label for="studio-edit-body">Post text</label>
              <textarea id="studio-edit-body" name="body" class="textarea w-full">{@studio_edit_text}</textarea>
              <label for="studio-edit-account">Destination account</label>
              <select id="studio-edit-account" name="account_id" class="select">
                <option
                  :if={
                    not Enum.any?(
                      @studio_post_detail.destinations,
                      &(&1.id == @studio_post_detail.post.account_id)
                    )
                  }
                  value={@studio_post_detail.post.account_id}
                  selected={@studio_edit_account == @studio_post_detail.post.account_id}
                >
                  Current account (unavailable)
                </option>
                <option
                  :for={account <- @studio_post_detail.destinations}
                  value={account.id}
                  selected={@studio_edit_account == account.id}
                >
                  {account.platform} · {account.handle || "Account"}
                </option>
              </select>
              <p
                :if={@studio_post_detail.post.status in ["approved", "planned"]}
                data-role="studio-edit-warning"
              >
                Saving changes revokes approval and cancels any plan.
              </p>
              <button type="submit" class="btn btn-outline">Save changes</button>
            </form>
            <button
              :if={
                @studio_post_detail.can_approve? and
                  (@studio_post_detail.post.status == "needs_approval" or
                     @studio_post_detail.needs_refresh?)
              }
              type="button"
              phx-click="studio_approve_post"
              data-role="studio-approve"
              class="btn btn-primary"
            >
              {if @studio_post_detail.needs_refresh?, do: "Refresh approval", else: "Approve content"}
            </button>
            <p :if={@studio_post_detail.can_approve? and @studio_post_detail.needs_refresh?}>
              The previous approver no longer has authority. Refreshing approval cancels any existing plan.
            </p>
            <form
              :if={
                @studio_post_detail.can_approve? and
                  @studio_post_detail.post.status == "needs_approval"
              }
              id="studio-request-changes-form"
              phx-submit="studio_request_changes"
              class="space-y-2"
            >
              <label for="studio-change-reason">What should change?</label>
              <textarea id="studio-change-reason" name="reason" class="textarea w-full">{@studio_change_reason}</textarea>
              <button type="submit" class="btn btn-outline">Request changes</button>
            </form>
            <button
              :if={@studio_post_detail.can_cancel? and @studio_post_detail.post.status == "draft"}
              type="button"
              phx-click="studio_discard_post"
              data-role="studio-discard"
              class="btn btn-ghost min-h-[44px]"
            >
              Discard draft
            </button>
            <button
              :if={@studio_post_detail.can_approve? and @studio_post_detail.post.status == "draft"}
              type="button"
              phx-click="studio_submit_post"
              data-role="studio-submit"
              class="btn btn-primary"
            >
              {if @studio_post_detail.post.rejected_at,
                do: "Resubmit for approval",
                else: "Submit for approval"}
            </button>
            <form
              :if={
                @studio_post_detail.can_approve? and not @studio_post_detail.needs_refresh? and
                  @studio_post_detail.post.status in ["approved", "planned"]
              }
              id="studio-plan-form"
              phx-submit="studio_plan_post"
              class="space-y-2"
            >
              <label for="studio-plan-time">Time ({@studio_post_detail.profile.timezone})</label>
              <input
                id="studio-plan-time"
                type="datetime-local"
                name="planned_at"
                value={@studio_plan_time}
                class="input"
              />
              <button class="btn btn-primary" type="submit">Plan in Burrow</button>
            </form>
            <button
              :if={@studio_post_detail.can_cancel? and @studio_post_detail.post.status == "planned"}
              type="button"
              phx-click="studio_cancel_plan"
              data-role="studio-cancel-plan"
              class="btn btn-ghost"
            >
              Cancel plan
            </button>
            <p :if={@studio_post_message} role="status">{@studio_post_message}</p>
            <p :if={@studio_post_error} role="alert">{@studio_post_error}</p>
          </section>
        </div>
        <aside class="min-w-0 space-y-3">
          <section class="rounded-box border border-base-content/25 bg-base-100 p-4">
            <h2 class="text-lg font-semibold">Agent ideas</h2>
            <p :if={@studio_pitches == []}>No agent ideas yet.</p>
            <ul :if={@studio_pitches != []} class="list-disc pl-5 space-y-1 marker:text-primary">
              <li :for={item <- @studio_pitches} data-role="studio-agent-idea">
                {item.idea.title}<span :if={@scope == :all}> · {item.profile.name}</span>
              </li>
            </ul>
            <button type="button" phx-click="select_tab" phx-value-tab="ideas" class="link">
              Open Ideas
            </button>
          </section>
          <section
            data-role="studio-trends"
            class="rounded-box border border-base-content/25 bg-base-100 p-4 space-y-3"
          >
            <h2
              data-role="studio-trends-heading"
              tabindex="-1"
              class="flex flex-wrap items-center gap-2 text-lg font-semibold"
            >
              What's moving
              <span class="badge badge-primary badge-outline badge-sm" data-role="wikipedia-badge">
                Wikipedia
              </span>
            </h2>
            <p>Most viewed on Wikipedia · English edition</p>
            <p :if={@studio_trend_configuration == :disabled}>
              Trend updates are switched off.
              <span :if={@studio_trends.current}>Stored data is shown.</span>
            </p>
            <p :if={@studio_trend_configuration == :unconfigured}>
              Trend source is not configured.
            </p>
            <p :if={
              @studio_trend_source_status && @studio_trend_source_status.status == "not_yet_available"
            }>
              Next daily dataset is unavailable.
            </p>
            <p :if={
              @studio_trend_source_status &&
                @studio_trend_source_status.status in ["throttled", "unavailable"]
            }>
              The source is currently unavailable.
              <span :if={@studio_trends.current}>The last successful data is shown.</span>
            </p>
            <p :if={is_nil(@studio_trends.current)}>No trend data available.</p>
            <button
              type="button"
              phx-click="studio_trends_refresh"
              data-role="trends-refresh"
              class="btn btn-ghost min-h-[44px]"
            >
              Refresh list
            </button>
            <div :if={@studio_trends.current} class="space-y-3">
              <p class="text-sm opacity-70">
                Reporting date {@studio_trends.current.reporting_date} · observed {Calendar.strftime(
                  @studio_trends.current.observed_at,
                  "%b %d, %Y at %H:%M UTC"
                )}
              </p>
              <p :if={stale_trends?(@studio_trends.current)}>
                Observation is stale.
              </p>
              <p>Showing up to {trend_display_limit()} articles in source order.</p>
              <button
                type="button"
                phx-click="studio_trend_filter"
                phx-value-filter="all"
                aria-pressed={to_string(@studio_trend_filter == "all")}
                class={[
                  "btn btn-sm min-h-[44px]",
                  if(@studio_trend_filter == "all", do: "btn-primary", else: "btn-ghost")
                ]}
              >
                All stories
              </button>
              <button
                type="button"
                phx-click="studio_trend_filter"
                phx-value-filter="ai"
                data-role="trends-ai-filter"
                aria-pressed={to_string(@studio_trend_filter == "ai")}
                class={[
                  "btn btn-sm min-h-[44px]",
                  if(@studio_trend_filter == "ai", do: "btn-primary", else: "btn-ghost")
                ]}
              >
                AI keywords
              </button>
              <p :if={@studio_trend_filter == "ai"}>
                Matches AI, artificial intelligence, machine learning or LLM in the title.
              </p>
              <p :if={
                Enum.all?(
                  @studio_trends.current.items,
                  &(not trend_matches?(&1, @studio_trend_filter))
                )
              }>
                No matching article titles.
              </p>
              <ul class="list-none space-y-3">
                <li
                  :for={
                    {item, position} <-
                      @studio_trends.current
                      |> displayed_trends(@studio_trend_filter)
                      |> Enum.with_index(1)
                  }
                  class="relative pl-7 space-y-2"
                >
                  <span
                    data-role="trend-rank"
                    class="absolute left-0 top-3 font-mono font-semibold tabular-nums text-primary"
                  >
                    {position}
                  </span>
                  <a
                    href={item.url}
                    target="_blank"
                    rel="noopener noreferrer"
                    class="link link-primary font-semibold break-words inline-flex min-h-[44px] items-center"
                  >
                    {item.title}
                  </a>
                  <p class="text-sm opacity-70">
                    {trend_movement(@studio_trends, item.id)} · {format_pageviews(item.pageviews)} pageviews
                  </p>
                  <button
                    :if={@scope != :all and @studio_profile_accessible?}
                    type="button"
                    phx-click="studio_trend_to_idea"
                    phx-value-id={item.id}
                    phx-value-snapshot_id={@studio_trends.current.id}
                    phx-value-profile_id={@profile.id}
                    data-role="trend-to-idea"
                    data-story-id={item.id}
                    class="btn btn-outline btn-sm min-h-[44px]"
                  >
                    {if MapSet.member?(@studio_saved_trends, item.id),
                      do: "Already saved",
                      else: "Turn into an idea"}
                  </button>
                </li>
                <li
                  :for={item <- absent_trends(@studio_trends)}
                  :if={trend_matches?(item, @studio_trend_filter)}
                  class="relative pl-7 space-y-2"
                >
                  <span aria-hidden="true" class="absolute left-0 top-3">–</span>
                  <a
                    href={item.url}
                    target="_blank"
                    rel="noopener noreferrer"
                    class="link link-primary break-words inline-flex min-h-[44px] items-center"
                  >
                    {item.title}
                  </a>
                  <p>Not in latest observed list</p>
                </li>
              </ul>
            </div>
            <p :if={@studio_trend_message} role="status">{@studio_trend_message}</p>
          </section>
          <.live_component
            :if={(@scope != :all and @profile) && @studio_profile_accessible?}
            module={PlatformWeb.SocialStudioPairing}
            id="studio-pairing"
            profile={@profile}
            user={@user}
          />
        </aside>
      </div>
    </section>
    """
  end

  defp trend_movement(trends, id) do
    case Social.Trends.Comparison.movement(trends.previous, trends.current)[id] do
      {:up, amount} ->
        "Up #{amount}"

      {:down, amount} ->
        "Down #{amount}"

      :unchanged ->
        "Unchanged"

      :new_in_sample ->
        "New in observed list"

      _ ->
        if trends.previous && trends.previous.reporting_date && trends.current.reporting_date &&
             Date.diff(trends.current.reporting_date, trends.previous.reporting_date) != 1,
           do: "No consecutive-day comparison",
           else: "No previous comparison"
    end
  end

  defp saved_trends(socket, profiles) do
    case {socket.assigns.scope, socket.assigns.user} do
      {{:profile, %{id: id}}, %{id: user_id}} ->
        case Enum.find(profiles, &(&1.id == id)) do
          nil -> MapSet.new()
          profile -> Social.Trends.saved_story_ids(profile.org_id, profile.id, user_id)
        end

      _ ->
        MapSet.new()
    end
  end

  defp format_pageviews(value),
    do: value |> Integer.to_string() |> String.replace(~r/\B(?=(\d{3})+(?!\d))/, ",")

  defp trend_display_limit, do: 10

  defp displayed_trends(snapshot, filter) do
    snapshot.items
    |> Enum.filter(&trend_matches?(&1, filter))
    |> Enum.take(trend_display_limit())
  end

  defp trend_matches?(_item, "all"), do: true

  defp trend_matches?(item, "ai") do
    Regex.match?(~r/\b(ai|artificial intelligence|machine learning|llms?)\b/iu, item.title)
  end

  defp absent_trends(%{previous: nil}), do: []

  defp absent_trends(%{previous: previous, current: current}) do
    movement = Social.Trends.Comparison.movement(previous, current)
    Enum.filter(previous.items, &(movement[&1.id] == :absent_from_sample))
  end

  def stale_trends?(snapshot) do
    config = Application.get_env(:social, :trends, [])

    hours =
      case Keyword.get(config, :stale_after_hours, 48) do
        n when is_integer(n) and n in 1..720 -> n
        _ -> 48
      end

    end_of_period =
      snapshot.reporting_date |> Date.add(1) |> DateTime.new!(~T[00:00:00], "Etc/UTC")

    DateTime.diff(DateTime.utc_now(), end_of_period, :second) > hours * 3600
  end

  defp trend_source_configured? do
    config = Application.get_env(:social, :trends, [])
    contact = Application.get_env(:social, :trends_wikimedia, []) |> Keyword.get(:contact)

    Keyword.get(config, :source) == "wikimedia_pageviews" and is_binary(contact) and
      String.valid?(contact) and String.trim(contact) != "" and byte_size(contact) <= 300 and
      not String.contains?(contact, ["\r", "\n", <<0>>])
  end

  defp trend_configuration do
    config = Application.get_env(:social, :trends, [])

    cond do
      Keyword.get(config, :enabled, false) != true -> :disabled
      not trend_source_configured?() -> :unconfigured
      true -> :enabled
    end
  end
end
