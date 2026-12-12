defmodule Plugins.ApiDigest.Summary do
  @moduledoc false
  # Calls one core function, so a version note can name it.
  def headline, do: "Nightly digest (plugin API #{Platform.Plugins.Api.current()})"
end
