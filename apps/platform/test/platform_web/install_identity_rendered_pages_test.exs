defmodule PlatformWeb.InstallIdentityRenderedPagesTest do
  @moduledoc """
  The install-identity guard's check, run over RENDERED pages (task 01a14b9e
  stage 6).

  `Platform.Regression.InstallIdentityGuardTest` scans the tracked tree. This
  test scans what a root admin is served on `/chat`, `/tasks` and
  `/admin/branding`: the full dead-render document (root layout, head and
  icon links included) and the connected LiveView render. It uses plain
  `InstallIdentityScanner.hits/1`, with no page-only exemption, so class
  names and attribute values count like any other text.

  Each page also gets a POSITIVE CONTROL: the same function, run over the
  same page HTML with one term planted (the operator org token, derived from
  the shipped bundle id so this file does not spell it), finds exactly the
  planted hit. A zero is only evidence if the check could have said
  otherwise on that very input.

  REDACTION (task 01a1f4ad). A page carries values generated per request:
  the CSRF token in the `csrf-token` meta, the signed `data-phx-session` and
  `data-phx-static` tokens and the random `phx-` ids. They are url-safe
  base64, so the scanner's camel-case split sometimes finds a short denied
  term inside one by chance, and the test failed at random. The page is
  scanned after `RenderedPageRedaction.redact/1`, which replaces only those
  values, and only when each has the shape its position generates; the
  scanner is unchanged and no term is exempted.

  DETERMINISTIC PLANTS prove the redaction both ways on every route, with
  the org token placed at a camel boundary inside a value of the generated
  shape: the csrf content of the document, and a `phx-` id and the payload
  segment of `data-phx-session` of the live render. Each plant is flagged
  on the unredacted page at its exact span and is gone after redaction. An
  over-reach plant (`hero-` and the org token, which is not the csrf shape)
  in the csrf content is still flagged after redaction, so the redaction
  cannot hide text written into a generated position.

  A failure names each hit's enclosing tag and attribute, never its bytes;
  set `INSTALL_IDENTITY_DISCLOSE=1` on a private rig to add the bytes.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Regression.InstallIdentityScanner, as: Scanner
  alias Platform.Regression.RenderedPageRedaction, as: Redaction
  alias Platform.Regression.InstallIdentityShapeDiagnostic, as: ShapeDiagnostic
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  @pages ["/chat", "/tasks", "/admin/branding"]

  defp root_admin_conn(conn) do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        email: "rendered-pages-#{n}@example.com",
        name: "Rendered Pages #{n}",
        oidc_sub: "oidc-rendered-pages-#{n}",
        preferences: %{"first_run_goal" => "existing"}
      })
      |> Repo.insert!()

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Tenancy.get_org_by_slug!(Tenancy.root_org_slug()).id,
      role: "admin"
    })
    |> Repo.insert!()

    Plug.Test.init_test_session(conn, %{"current_user_id" => user.id})
  end

  # The planted term goes in the middle of the page, inside a class
  # attribute, the place stage 6's finding was.
  defp plant(html, term) do
    at = div(byte_size(html), 2)
    planted = ~s(<span class="hero-#{term} size-4"></span>)

    {binary_part(html, 0, at) <> planted <> binary_part(html, at, byte_size(html) - at),
     at + byte_size(~s(<span class="hero-))}
  end

  # A value of `len` url-safe base64 bytes whose interior holds the org
  # token at a camel boundary ("Zq" + capitalised token + "Q" + filler), and
  # the byte offset of the token inside it.
  defp generated_like(len, org) do
    head = "Zq" <> String.capitalize(org) <> "Q"
    filler = String.duplicate("x7", len)
    {binary_part(head <> filler, 0, len), 2}
  end

  # `html` with every occurrence of `value` swapped for `replacement` (same
  # length, so no other offset moves), and the spans the scanner must report
  # on the result: the page's own hits outside `value`, plus the org token at
  # `inner` inside each occurrence.
  defp swap(html, value, replacement, inner, org) do
    true = byte_size(value) == byte_size(replacement)
    at = for {p, _} <- :binary.matches(html, value), do: p
    true = at != []

    outside =
      Enum.reject(Scanner.hits(html), fn {s, l} ->
        Enum.any?(at, &(s < &1 + byte_size(value) and s + l > &1))
      end)

    planted = :binary.replace(html, value, replacement, [:global])
    {planted, Enum.sort(outside ++ for(p <- at, do: {p + inner, byte_size(org)}))}
  end

  defp attr_value!(html, regex) do
    [_, value] = Regex.run(regex, html)
    value
  end

  defp hit_message(html, hits) do
    shape = ShapeDiagnostic.when_hits(html, hits, &ShapeDiagnostic.describe/2)
    context = ShapeDiagnostic.when_hits(html, hits, &ShapeDiagnostic.context/2)

    disclosed =
      if System.get_env("INSTALL_IDENTITY_DISCLOSE") == "1",
        do: ShapeDiagnostic.when_hits(html, hits, &ShapeDiagnostic.disclose/2),
        else: ""

    [shape, context, disclosed]
    |> Enum.reject(&(&1 == ""))
    |> case do
      [] -> ""
      parts -> " (" <> Enum.join(parts, " | ") <> ")"
    end
  end

  # Plant one generated-shape value. `nil` when it is flagged at its exact
  # spans unredacted and is clean once redacted, else what went wrong. The
  # caller asserts every plant at once, so one failure does not hide the
  # others.
  defp plant_failure(where, html, value, replacement, inner, org) do
    {planted, expected} = swap(html, value, replacement, inner, org)
    redacted = Redaction.redact(planted)
    left = Scanner.hits(redacted)

    cond do
      Scanner.hits(planted) != expected ->
        "#{where}: plant not flagged at its exact span unredacted"

      left != [] ->
        "#{where}: plant still flagged after redaction at " <>
          inspect(left) <> hit_message(redacted, left)

      true ->
        nil
    end
  end

  @csrf ~r/<meta name="csrf-token" content="([^"]*)"/
  @phx_id ~r/\sid="(phx-[^"]*)"/
  @session ~r/\sdata-phx-session="([^"]*)"/

  for path <- @pages do
    test "#{path}: hits/1 is empty on the dead render and the live render, and fires on a plant",
         %{conn: conn} do
      conn = root_admin_conn(conn)

      document = conn |> get(unquote(path)) |> html_response(200)
      {:ok, _view, live_html} = live(conn, unquote(path))

      for {label, html} <- [document: document, live: live_html] do
        # not vacuous: a real shell page, with the theme picker in it
        # (task 01a1557a stage 4 replaced the theme toggle; Burrow redesign
        # 22 moved it into the desktop sidebar)
        assert html =~ ~s(id="mode-toggle"), "#{label} render has no shell"
        assert html =~ ~s(data-theme-chip), "#{label} render has no theme picker chips"

        redacted = Redaction.redact(html)
        hits = Scanner.hits(redacted)

        assert hits == [],
               "#{unquote(path)} #{label} render carries install identity at " <>
                 inspect(hits) <> hit_message(redacted, hits)

        # POSITIVE CONTROL on the same (redacted) HTML
        org = Scanner.published_org_token()
        {planted, offset} = plant(redacted, org)
        assert Scanner.hits(planted) == [{offset, byte_size(org)}]
      end

      org = Scanner.published_org_token()

      # (i) document: the csrf meta content
      csrf = attr_value!(document, @csrf)
      {csrf_token, csrf_inner} = generated_like(byte_size(csrf), org)

      # (ii) live: one phx- id, and the payload segment of data-phx-session
      "phx-" <> id_tail = id = attr_value!(live_html, @phx_id)
      {id_token, id_inner} = generated_like(byte_size(id_tail), org)

      # the signature is replaced by filler too, so the planted session
      # value holds no random bytes at all
      session = attr_value!(live_html, @session)
      [sig_head, payload, sig] = String.split(session, ".")
      {payload_token, payload_inner} = generated_like(byte_size(payload), org)
      filler = binary_part(String.duplicate("x7", byte_size(sig)), 0, byte_size(sig))

      failures =
        Enum.reject(
          [
            plant_failure(
              "#{unquote(path)} document csrf",
              document,
              csrf,
              csrf_token,
              csrf_inner,
              org
            ),
            plant_failure(
              "#{unquote(path)} live phx id",
              live_html,
              id,
              "phx-" <> id_token,
              4 + id_inner,
              org
            ),
            plant_failure(
              "#{unquote(path)} live session payload",
              live_html,
              session,
              Enum.join([sig_head, payload_token, filler], "."),
              byte_size(sig_head) + 1 + payload_inner,
              org
            )
          ],
          &is_nil/1
        )

      assert failures == [], Enum.join(failures, "; ")

      # (iii) over-reach: identity text in the csrf content that is NOT the
      # generated shape stays flagged after redaction
      wrong_shape = "hero-" <> org
      planted = String.replace(document, ~s(content="#{csrf}"), ~s(content="#{wrong_shape}"))
      redacted = Redaction.redact(planted)
      marker = ~s(name="csrf-token" content="hero-)
      {at, _} = :binary.match(redacted, marker)

      assert Scanner.hits(redacted) == [{at + byte_size(marker), byte_size(org)}],
             "#{unquote(path)} document: a wrong-shape csrf value was redacted"

      # the document is the whole page: head, manifest link and icon links
      assert document =~ ~s(rel="manifest")
      assert document =~ ~s(href="/images/favicon-32.png")
    end
  end
end
