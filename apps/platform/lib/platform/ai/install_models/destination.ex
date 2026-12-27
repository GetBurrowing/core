defmodule Platform.AI.InstallModels.Destination do
  @moduledoc """
  The words that tell an admin where a feature's data goes (task 01a2b8da
  stage 1). `recipient/2` is also what the admin confirms:
  `Platform.AI.InstallModels.put/4` refuses unless the confirmed string
  equals `recipient/2` for the attrs being saved.

  The copy never claims a destination is private, safe, secure or verified:
  Burrow cannot know who runs an OpenAI-compatible server, and it says so.
  """

  alias Platform.AI.InstallModels.Features

  @anthropic "Anthropic (api.anthropic.com)"
  @openai "OpenAI (api.openai.com)"
  @unknown_operator "Burrow can't tell who runs this server. It is only private if you or your organisation run it."

  @attr_atoms %{
    "provider" => :provider,
    "base_url" => :base_url,
    "credential_id" => :credential_id
  }

  @doc """
  Who receives the data: `"Anthropic (api.anthropic.com)"`,
  `"OpenAI (api.openai.com)"`, `"the server at <host[:port]>"` or `"off"`.
  nil when the attrs name no provider or an openai_compatible base URL
  without a host.
  """
  @spec recipient(String.t(), map()) :: String.t() | nil
  def recipient(_feature, attrs) when is_map(attrs) do
    case field(attrs, "provider") do
      "off" -> "off"
      "anthropic" -> @anthropic
      "openai" -> @openai
      "openai_compatible" -> server(field(attrs, "base_url"))
      _ -> nil
    end
  end

  def recipient(_feature, _attrs), do: nil

  @doc """
  The data-destination sentence shown beside the save decision:
  `"<Data sent> will be sent to <recipient>."`, then the feature's
  `scope_note` if it has one (file cards: new uploads only), then for an
  OpenAI-compatible server a sentence saying Burrow can't tell who runs it. For Off it
  is `off_effect/1`.
  """
  @spec disclosure(String.t(), map()) :: String.t() | nil
  def disclosure(feature, attrs) do
    with %{} = f <- Features.get(feature),
         recipient when is_binary(recipient) <- recipient(feature, attrs) do
      case field(attrs, "provider") do
        "off" ->
          off_effect(feature)

        "openai_compatible" ->
          sentence(f, recipient) <> " " <> @unknown_operator

        _ ->
          sentence(f, recipient)
      end
    else
      _ -> nil
    end
  end

  @doc """
  The sentence shown next to the Test button. Testing happens BEFORE the
  confirm step, and it sends the chosen key (if any) and a one-line test
  message to the typed address; this says so. It sends none of the
  feature's own data.
  """
  @spec test_disclosure(String.t(), map()) :: String.t() | nil
  def test_disclosure(feature, attrs) do
    with %{} = f <- Features.get(feature),
         recipient when is_binary(recipient) and recipient != "off" <- recipient(feature, attrs) do
      what =
        if present?(field(attrs, "credential_id")),
          do: "the chosen key and a one-line test message",
          else: "a one-line test message"

      "Test sends #{what} to #{recipient} now, before you confirm. It sends none of #{f.data_sent}."
    else
      _ -> nil
    end
  end

  defp sentence(f, recipient) do
    base = "#{capitalize(f.data_sent)} will be sent to #{recipient}."

    case Map.get(f, :scope_note) do
      note when is_binary(note) -> base <> " " <> note
      _ -> base
    end
  end

  @doc "What turning the feature off does."
  @spec off_effect(String.t()) :: String.t() | nil
  def off_effect(feature) do
    case Features.get(feature) do
      nil ->
        nil

      f ->
        "#{f.label} will stop. #{capitalize(f.data_sent)} will not be sent to any provider."
    end
  end

  @doc "The fixed sentence for an OpenAI-compatible server's unknown operator."
  @spec unknown_operator() :: String.t()
  def unknown_operator, do: @unknown_operator

  defp server(base_url) when is_binary(base_url) do
    case URI.parse(String.trim(base_url)) do
      %URI{host: host} = uri when is_binary(host) and host != "" ->
        "the server at " <> host_port(uri)

      _ ->
        nil
    end
  end

  defp server(_base_url), do: nil

  # The port only when it is not the scheme's default.
  defp host_port(%URI{scheme: "http", port: 80, host: host}), do: host
  defp host_port(%URI{scheme: "https", port: 443, host: host}), do: host
  defp host_port(%URI{port: port, host: host}) when is_integer(port), do: "#{host}:#{port}"
  defp host_port(%URI{host: host}), do: host

  defp field(attrs, key) do
    case Map.get(attrs, key, Map.get(attrs, Map.fetch!(@attr_atoms, key))) do
      value when is_binary(value) -> String.trim(value)
      other -> other
    end
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp capitalize(other), do: other
end
