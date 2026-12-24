defmodule Platform.Hosting.ReturnToTest do
  use ExUnit.Case, async: true

  alias Platform.Hosting.ReturnTo

  test "a path here, as it is and as it is carried" do
    for path <- [
          "/",
          "/admin",
          "/admin#agent-usage",
          "/control/usage?x=1&y=2",
          "/hosting/credits/returned?to=%2Fadmin%23agent-usage",
          "/a?name=J%C3%B6rg"
        ],
        do: assert(ReturnTo.safe(path) == {:ok, path})
  end

  # Mutant: look at the path only as it is -> red.
  test "refused at any step of decoding" do
    for path <- [
          "",
          "admin",
          "https://evil.test",
          "//evil.test",
          "/a//evil.test",
          "/\\evil.test",
          "/%2Fevil.test",
          "/%5Cevil.test",
          "/a?to=%2F%2Fevil.test",
          "/a?to=%252F%252Fevil.test",
          "/a?to=%25252F%25252Fevil.test",
          "/a?to=%2525252F%2525252Fevil.test",
          "/a?to=%09x",
          "/a%00",
          "/a%7F",
          "/a%20b",
          "/a%E2%80%A8b",
          "/%FF",
          "/" <> String.duplicate("a", 512),
          nil,
          %{}
        ],
        do: assert({path, ReturnTo.safe(path)} == {path, :error})
  end

  test "with_credits keeps the rest of the path and replaces an earlier word" do
    assert ReturnTo.with_credits("/admin#agent-usage", "sales_off") ==
             "/admin?credits=sales_off#agent-usage"

    assert ReturnTo.with_credits("/control/usage?a=1&credits=returned", "unreachable") ==
             "/control/usage?a=1&credits=unreachable"
  end
end
