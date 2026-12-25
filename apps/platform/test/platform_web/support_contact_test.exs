defmodule PlatformWeb.SupportContactTest do
  @moduledoc """
  "Contact support" is a button with the address that Burrow Cloud sent, or it isn't
  there, and then no sentence asks anybody to contact somebody (task 01a29583). Per
  place, with and without an address. Members and guests never get it.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.AgentUsageFixtures, only: [link!: 2, unlink!: 0]

  alias Platform.Accounts.User
  alias Platform.Hosting.UsageNotices
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.Components.Meetings.ServiceNotice
  alias PlatformWeb.Components.ReplyFailureRow
  alias PlatformWeb.ControlCenter.{CharacterWays, MeteredPicker}

  @address "mailto:help@example.test"
  @prepaid %{"mode" => "prepaid", "balance_millicredits" => 5_000}

  defp user!(role) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{email: "sc-#{n}@example.com", name: "U#{n}", oidc_sub: "sc-#{n}"})

    Repo.insert!(%OrgMembership{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: role
    })

    user
  end

  # The address of "Contact support" in `html`, nil without the button.
  defp contact(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("a")
    |> Enum.filter(&(&1 |> LazyHTML.text() |> String.trim() == "Contact support"))
    |> case do
      [] -> nil
      [a] -> a |> LazyHTML.attribute("href") |> hd()
    end
  end

  defp text(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.replace(~r/\s+/, " ")

  # Each address, then an install without Burrow Cloud.
  defp each_address(check) do
    for address <- [@address, "https://help.example.test/ask", nil] do
      link!(%{support_contact: address}, @prepaid)
      check.(address)
    end

    unlink!()
    check.(nil)
  end

  # Mutants: the address isn't read; the button is there without one; for a member -> red.
  test "no models: every picker" do
    each_address(fn address ->
      for {admin?, line, href} <- [
            {true, "No models are available on this install yet.", address},
            {false, "No models are available yet.", nil}
          ] do
        picker = %{
          MeteredPicker.loading(admin?)
          | status: :none,
            support_contact: PlatformWeb.AgentUsageCopy.support_contact()
        }

        for html <- [
              render_component(&MeteredPicker.form/1, picker: picker),
              render_component(&CharacterWays.model_choices/1,
                id: "m",
                picker: picker,
                retry: "r"
              )
            ] do
          assert text(html) =~ line
          assert contact(html) == href
          unless href, do: refute(text(html) =~ ~r/contact/i)
        end

        # Only there. Mutant: beside any line of the picker -> red.
        for status <- [:failed, :loading, :ready] do
          other = %{picker | status: status, usage: %{@prepaid | "balance_millicredits" => 0}}

          html =
            render_component(&CharacterWays.model_choices/1, id: "m", picker: other, retry: "r")

          assert {status, contact(html)} == {status, nil}
        end
      end
    end)
  end

  test "the picker brings the address along" do
    link!(%{support_contact: @address}, @prepaid)
    assert MeteredPicker.load(true).support_contact == @address
  end

  test "a model that isn't available: the line in chat" do
    {admin, member} = {user!("admin"), user!("member")}

    msg = %{
      id: Ecto.UUID.generate(),
      content: "x",
      metadata: %{"cause" => "price_not_configured", "agent_id" => nil, "usage" => %{}}
    }

    each_address(fn address ->
      for {viewer, line, href} <- [
            {admin, "This agent can't reply: its model isn't available on this install.",
             address},
            {member, "This agent can't reply: its model isn't available right now.", nil}
          ] do
        html = render_component(&ReplyFailureRow.row/1, msg: msg, viewer_user_id: viewer.id)
        assert text(html) =~ line
        assert contact(html) == href
        unless href, do: refute(text(html) =~ ~r/contact/i)
      end

      # Mutant: a way to support beside another cause -> red.
      for cause <- Platform.Chat.ReplyFailure.usage_causes(), cause != :price_not_configured do
        msg = put_in(msg.metadata["cause"], Atom.to_string(cause))
        html = render_component(&ReplyFailureRow.row/1, msg: msg, viewer_user_id: admin.id)
        refute html =~ "usage-refusal-contact", inspect(cause)
      end
    end)
  end

  test "transcription that isn't set up: the strap in a meeting" do
    state = %{transcription: %{tier: :down, reason: :price_not_configured, refusal: %{}}}

    each_address(fn address ->
      [admin] = ServiceNotice.notices(state, role: :admin)

      assert admin.text ==
               "Transcription isn't set up for this install yet. Audio and video continue."

      assert {admin.action, admin.href} == {address && "Contact support", address}

      for role <- [:member, :guest] do
        [notice] = ServiceNotice.notices(state, role: role)
        assert {notice.action, notice.href} == {nil, nil}
      end
    end)
  end

  test "who raises a limit that only the owner can raise: one sentence, three places" do
    line = "The owner can raise it with the link in the newest email about this Burrow."
    assert UsageNotices.owner_raises() == line
    at_ceiling = %{"monthly_limit_millicredits" => 50_000, "ceiling_millicredits" => 50_000}

    {dictation, nil} =
      PlatformWeb.AgentUsageCopy.panel_stop(
        %{},
        %{code: :monthly_cap_reached, limit: "dictation"},
        false
      )

    for text <- [
          UsageNotices.line(90, at_ceiling),
          PlatformWeb.AgentUsageCopy.ceiling_line(at_ceiling),
          dictation
        ] do
      assert String.ends_with?(text, " " <> line)
    end
  end

  # The code itself, comments too, so that no place is forgotten.
  test "nothing says \"install-status page\" or \"hosting provider\"" do
    files = Path.wildcard(Path.join(File.cwd!(), "lib/**/*.{ex,heex}"))
    assert length(files) > 500

    for file <- files do
      # A sentence can be broken over two lines, or two strings.
      code = file |> File.read!() |> String.replace(~r/"\s*<>\s*"|\s+/, " ")
      code = String.replace(code, ~r/ +/, " ")
      refute code =~ ~r/install-status page|hosting provider/i, file
    end
  end
end
