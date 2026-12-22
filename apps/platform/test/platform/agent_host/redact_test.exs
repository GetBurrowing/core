defmodule Platform.AgentHost.RedactTest do
  @moduledoc """
  What "Recent output" may show of a native agent's pane (task 01a10322
  stage 6). The agent host applies the same rules first
  (`services/agent-host/src/pane.ts`); core applies them again, so this pass
  must be idempotent over the host's output.
  """
  use ExUnit.Case, async: true

  alias Platform.AgentHost.Redact

  test "a login screen is withheld whole, whatever the host said" do
    for line <- [
          " Select login method:",
          " Paste code here if prompted >",
          " Browser didn't open? Use the url below to sign in (c to copy)",
          " Browser didn't open? Use the URL below to sign in (c to copy)",
          "https://claude.com/cai/oauth/authorize?code=true&state=x",
          "  Detected a custom API key in your environment"
        ] do
      assert Redact.pane(%{"lines" => ["ok", line], "hidden" => nil}) == %{
               lines: [],
               hidden: :login
             }
    end

    assert Redact.pane(%{"lines" => ["anything"], "hidden" => "login"}) == %{
             lines: [],
             hidden: :login
           }
  end

  test "ordinary lines pass, scrubbed (positive control)" do
    assert Redact.pane(%{
             "lines" => [
               "hello",
               "key sk-ant-api03-abcDEF_123 here",
               "export ANTHROPIC_API_KEY=whatever",
               "CLAUDE_CODE_OAUTH_TOKEN: tok",
               "Authorization: Bearer abc.def",
               "https://example.com/cb?code=abc&x=1",
               7
             ]
           }) == %{
             lines: [
               "hello",
               "key sk-ant-[redacted] here",
               "export ANTHROPIC_API_KEY=[redacted]",
               "CLAUDE_CODE_OAUTH_TOKEN: [redacted]",
               "Authorization: Bearer [redacted]",
               "https://example.com/cb?code=[redacted]&x=1"
             ],
             hidden: nil
           }
  end

  test "scrubbing is idempotent: the host's output is not scrubbed twice over" do
    once = Redact.line("sk-ant-api03-abc ANTHROPIC_API_KEY=x Bearer y https://e.com/?code=z")
    assert Redact.line(once) == once

    assert once ==
             "sk-ant-[redacted] ANTHROPIC_API_KEY=[redacted] Bearer [redacted] https://e.com/?code=[redacted]"
  end

  test "lines are capped" do
    out = Redact.lines(Enum.map(1..300, &"l#{&1}") ++ [String.duplicate("x", 900)])
    assert length(out) == 200
    assert String.length(List.last(out)) == 500
  end

  describe "an openai_compatible agent's output (task 01a2337d stage 3)" do
    @cases [
      {"Authorization: Bearer abc.def-123", "Authorization: Bearer [redacted]"},
      {"key sk-proj-ABCDEFGH123 used", "key [redacted] used"},
      {"GET https://user:pass@host/v1", "GET https://[redacted]@host/v1"},
      {"GET /x?token=abc&key=def&api_key=g&apikey=h&access_token=i&q=1",
       "GET /x?token=[redacted]&key=[redacted]&api_key=[redacted]&apikey=[redacted]&access_token=[redacted]&q=1"},
      {~s({"apiKey": "v1", "token":"v2", "secret": "v3", "password": "v4", "authorization": "v5", "auth": "v6"}),
       ~s({"apiKey": "[redacted]", "token":"[redacted]", "secret": "[redacted]", "password": "[redacted]", "authorization": "[redacted]", "auth": "[redacted]"})},
      {"apiKey: v1 api_key=v2 token: 'v3' secret=v4 password: v5",
       "apiKey: [redacted] api_key=[redacted] token: '[redacted]' secret=[redacted] password: [redacted]"}
    ]

    test "each endpoint rule, the same as the bridge's and the host's, and idempotent" do
      for {input, want} <- @cases do
        assert Redact.endpoint_line(input) == want, input
        assert Redact.endpoint_line(want) == want, want
      end
    end

    test "the rules apply when the host marks the pane with the harness" do
      assert Redact.pane(%{
               "lines" => ["see ?token=abc", "GET https://u:p@h/"],
               "hidden" => nil,
               "harness" => "openai_compatible"
             }) == %{lines: ["see ?token=[redacted]", "GET https://[redacted]@h/"], hidden: nil}
    end

    test "POSITIVE CONTROL: a Claude Code pane without the mark is scrubbed exactly as before" do
      assert Redact.pane(%{"lines" => ["see ?token=abc"], "hidden" => nil}) ==
               %{lines: ["see ?token=abc"], hidden: nil}
    end
  end
end
