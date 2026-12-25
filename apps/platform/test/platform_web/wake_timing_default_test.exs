defmodule PlatformWeb.WakeTimingDefaultTest do
  @moduledoc """
  The wake timing readout's "on by default" setting (task 01a2ab9f, preview
  trial). The page gets a yes or nothing: one meta tag in the root layout,
  rendered only when the install was started with `WAKE_TIMING_DEFAULT`.
  """

  # The setting is application env, read at render time.
  use PlatformWeb.ConnCase, async: false

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Repo

  setup do
    previous = Application.get_env(:platform, :wake_timing_default)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:platform, :wake_timing_default)
      else
        Application.put_env(:platform, :wake_timing_default, previous)
      end
    end)

    :ok
  end

  # The dead render of a LiveView route: the response that carries the root
  # layout.
  defp page(conn) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "wake_default_#{n}@example.com",
        name: "Wake Default User",
        oidc_sub: "oidc-wake-default-#{n}"
      })

    {:ok, space} = Chat.create_space(%{name: "Wake Default Space", slug: "wake-default-#{n}"})

    conn
    |> init_test_session(current_user_id: user.id)
    |> get(~p"/chat/#{space.slug}")
    |> html_response(200)
  end

  test "without the setting the page says nothing about wake timing", %{conn: conn} do
    Application.delete_env(:platform, :wake_timing_default)
    refute page(conn) =~ "wake-timing"
  end

  test "switched off, the page says nothing about wake timing", %{conn: conn} do
    Application.put_env(:platform, :wake_timing_default, false)
    refute page(conn) =~ "wake-timing"
  end

  test "switched on, the page carries one yes and nothing else", %{conn: conn} do
    Application.put_env(:platform, :wake_timing_default, true)
    html = page(conn)

    assert [_] = Regex.scan(~r/wake-timing/, html)
    assert html =~ ~r/<meta[^>]*name="wake-timing-default"[^>]*content="yes"/
  end

  test "any value but true keeps it off", %{conn: conn} do
    Application.put_env(:platform, :wake_timing_default, "yes")
    refute page(conn) =~ "wake-timing"
  end
end
