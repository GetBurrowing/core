defmodule Platform.Regression.RenderedPageRedaction do
  @moduledoc """
  Redacts the values a rendered page GENERATES per request before the
  install-identity scan reads the page.

  A rendered page carries random tokens nobody chose: the CSRF token in the
  `csrf-token` meta, the signed `data-phx-session` / `data-phx-static`
  tokens on a LiveView container and the random `phx-` ids. They are
  base64url, so `InstallIdentityScanner.hits/1`, which splits every
  alphanumeric run into camel-case pieces, sometimes finds a short denied
  term inside one by chance. That is a property of rendered pages, not of
  the tracked tree, so the redaction lives here, beside the page test, and
  the scanner is left alone: it also guards the tracked tree and has no
  page-only exemption.

  This mirrors the installer's render scan (`render_identity_scan.py`
  through `burrow_install/secrets.py`'s `redact/2`): collect the VALUES
  found at an explicit allowlist of generated positions, then replace every
  occurrence of each value, longest first, with a fixed placeholder. It
  redacts only generated values, never identity text:

    * a value is taken only from a listed position, and only when it has
      the shape that position generates (see `@positions`). A value at a
      listed position that fails its shape is left in place and scanned, so
      identity text written into one of those attributes is still found;
    * no denylist term is dropped and nothing is exempted in the scanner.
  """

  @placeholder "generatedvalue"

  # {tag, attribute, shape}. Lengths measured on rendered pages (task
  # 01a1f4ad stage 1, step 0).
  #
  # csrf-token meta content: Plug.CSRFProtection's masked token, url-safe
  # base64 of random bytes.
  @csrf_shape ~r/\A[A-Za-z0-9_-]{56}\z/
  # data-phx-session / data-phx-static: Phoenix.Token signed, three
  # dot-separated url-safe base64 segments.
  @signed_shape ~r/\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z/
  # Random ids: "phx-" + Phoenix.LiveView.Utils.random_id/0's url-safe
  # base64 (16 bytes). The LiveView container's `id`, and an upload's ref,
  # whose value is the upload input's `id` and recurs in that input's
  # `data-phx-upload-ref` and the drop zone's `phx-drop-target`.
  @phx_id_shape ~r/\Aphx-[A-Za-z0-9_-]{16}\z/

  @doc "The fixed text every redacted value is replaced with."
  def placeholder, do: @placeholder

  @doc """
  `html` with every generated value replaced by `placeholder/0`. Only
  values at an allowlisted position that pass that position's shape guard
  are replaced, everywhere they occur, longest first.
  """
  def redact(html) when is_binary(html) do
    html
    |> generated_values()
    |> Enum.sort_by(&{-byte_size(&1), &1})
    |> Enum.reduce(html, fn value, acc -> :binary.replace(acc, value, @placeholder, [:global]) end)
  end

  @doc "The distinct generated values `redact/1` replaces in `html`."
  def generated_values(html) when is_binary(html) do
    for {tag, attrs} <- tags(html),
        value <- position_values(tag, attrs),
        uniq: true,
        do: value
  end

  defp position_values(tag, attrs) do
    csrf =
      if tag == "meta" and attrs["name"] == "csrf-token",
        do: [attrs["content"]],
        else: []

    signed = [attrs["data-phx-session"], attrs["data-phx-static"]]
    id = [attrs["id"]]

    Enum.filter(csrf, &shape?(&1, @csrf_shape)) ++
      Enum.filter(signed, &shape?(&1, @signed_shape)) ++
      Enum.filter(id, &shape?(&1, @phx_id_shape))
  end

  defp shape?(value, shape), do: is_binary(value) and value =~ shape

  defp tags(html) do
    for [_, tag, body] <- Regex.scan(~r/<([a-zA-Z][a-zA-Z0-9-]*)((?:[^>"]|"[^"]*")*)>/, html) do
      attrs =
        for [_, name, value] <- Regex.scan(~r/([^\s"'=<>\/]+)="([^"]*)"/, body),
            into: %{},
            do: {name, value}

      {String.downcase(tag), attrs}
    end
  end
end
