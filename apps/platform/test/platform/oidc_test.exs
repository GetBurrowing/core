defmodule Platform.OIDCTest do
  @moduledoc """
  rbac-external-users M2 stage 1: the OIDC external-marker claim readers.
  `external_claim?/1` is the pure predicate `normalize_oidc_user/1` delegates
  to, so exercising it here covers the claim-shape matrix the plan pins.
  """
  use ExUnit.Case, async: true

  alias Platform.OIDC

  describe "authorize_url/0 scope" do
    test "requests the `groups` scope so Pocket-ID releases the external-user claim" do
      {:ok, %{url: url}} = OIDC.authorize_url()

      scope =
        url
        |> URI.parse()
        |> Map.get(:query)
        |> URI.decode_query()
        |> Map.get("scope")

      assert scope
      assert scope =~ "groups"
      # The full default scope is threaded through unchanged.
      assert scope == "openid email profile groups"
    end

    # Task 01a1ccd4 stage 4 (M9): carry-over sign-in between installs relies
    # on the IdP answering silently when it already has a session. A
    # `prompt` (login, consent, select_account) or `max_age` would force a
    # credential prompt on every switch.
    test "carries no prompt or max_age, and this install's own client_id" do
      {:ok, %{url: url}} = OIDC.authorize_url()
      query = url |> URI.parse() |> Map.get(:query) |> URI.decode_query()

      refute Map.has_key?(query, "prompt")
      refute Map.has_key?(query, "max_age")
      assert query["client_id"] == Application.get_env(:platform, :oidc)[:client_id]
    end

    test "an OIDC_SCOPE override (config :scope) replaces the default" do
      original = Application.get_env(:platform, :oidc, [])

      try do
        Application.put_env(
          :platform,
          :oidc,
          Keyword.put(original, :scope, "openid email profile groups roles")
        )

        {:ok, %{url: url}} = OIDC.authorize_url()

        scope =
          url
          |> URI.parse()
          |> Map.get(:query)
          |> URI.decode_query()
          |> Map.get("scope")

        assert scope == "openid email profile groups roles"
      after
        Application.put_env(:platform, :oidc, original)
      end
    end
  end

  describe "external_group/0 + external_claim/0" do
    test "read the configured marker value and claim name (test defaults)" do
      # config/test.exs pins the marker (config.exs sets none, task 01a14dd9);
      # external_claim's "groups" is the config.exs base default.
      assert OIDC.external_group() == "globex-external"
      assert OIDC.external_claim() == "groups"
    end
  end

  # Task 019ff7ff stage 2 — the claim's VALUES, not its truthiness.
  describe "claim_groups/1" do
    test "a list comes back as a list of strings, order preserved" do
      assert OIDC.claim_groups(%{"groups" => ["employees", "acme-client"]}) ==
               ["employees", "acme-client"]
    end

    test "a bare string wraps to a one-element list" do
      assert OIDC.claim_groups(%{"groups" => "acme-client"}) == ["acme-client"]
    end

    test "nil, absent, and malformed claims all yield []" do
      assert OIDC.claim_groups(%{"groups" => nil}) == []
      assert OIDC.claim_groups(%{"sub" => "x"}) == []
      assert OIDC.claim_groups(%{"groups" => %{"nested" => true}}) == []
      assert OIDC.claim_groups(%{"groups" => 42}) == []
    end

    test "non-binary members of a list are dropped, binaries kept" do
      assert OIDC.claim_groups(%{"groups" => ["acme-client", 42, nil, %{}]}) == ["acme-client"]
    end

    test "non-map input -> []" do
      assert OIDC.claim_groups(nil) == []
      assert OIDC.claim_groups("groups") == []
    end

    test "reads the configured claim NAME, not a hardcoded \"groups\"" do
      original = Application.get_env(:platform, :oidc, [])

      try do
        Application.put_env(:platform, :oidc, Keyword.put(original, :external_claim, "roles"))
        assert OIDC.claim_groups(%{"roles" => ["acme-client"]}) == ["acme-client"]
        # Anti-vacuity: the OLD claim name no longer reads.
        assert OIDC.claim_groups(%{"groups" => ["acme-client"]}) == []
      after
        Application.put_env(:platform, :oidc, original)
      end
    end

    test "does NOT depend on external_group being configured (values are data, not a marker)" do
      original = Application.get_env(:platform, :oidc, [])

      try do
        Application.put_env(:platform, :oidc, Keyword.put(original, :external_group, nil))
        assert OIDC.claim_groups(%{"groups" => ["acme-client"]}) == ["acme-client"]
        # Control: the predicate DOES go false under the same config.
        refute OIDC.external_claim?(%{"groups" => ["globex-external"]})
      after
        Application.put_env(:platform, :oidc, original)
      end
    end
  end

  # Task 01a14dd9 stage 1: OIDC_EXTERNAL_GROUP has no default, so nil is the
  # unconfigured state of every fresh install.
  describe "external marker with no default (task 01a14dd9)" do
    test "with external_group nil, external_claim? is false for every claims shape" do
      original = Application.get_env(:platform, :oidc, [])

      try do
        Application.put_env(:platform, :oidc, Keyword.put(original, :external_group, nil))
        assert OIDC.external_group() == nil

        for claims <- [
              %{"groups" => ["globex-external"]},
              %{"groups" => "globex-external"},
              %{"groups" => [nil]},
              %{"groups" => [""]},
              %{"groups" => ""},
              %{"groups" => []},
              %{}
            ] do
          refute OIDC.external_claim?(claims), "flagged #{inspect(claims)} with no marker"
        end
      after
        Application.put_env(:platform, :oidc, original)
      end
    end

    test "with the marker absent from the keyword list entirely, nothing is flagged" do
      original = Application.get_env(:platform, :oidc, [])

      try do
        Application.put_env(:platform, :oidc, Keyword.delete(original, :external_group))
        assert OIDC.external_group() == nil
        refute OIDC.external_claim?(%{"groups" => ["globex-external"]})
      after
        Application.put_env(:platform, :oidc, original)
      end
    end

    test "with the pinned placeholder, a claims map carrying it is external" do
      assert OIDC.external_group() == "globex-external"
      assert OIDC.external_claim?(%{"groups" => ["employees", OIDC.external_group()]})
      refute OIDC.external_claim?(%{"groups" => ["employees"]})
    end
  end

  describe "external_claim?/1" do
    test "list containing the group -> true" do
      assert OIDC.external_claim?(%{"groups" => ["employees", "globex-external"]})
    end

    test "list without the group -> false" do
      refute OIDC.external_claim?(%{"groups" => ["employees", "partners"]})
    end

    test "bare string equal to the group -> true" do
      assert OIDC.external_claim?(%{"groups" => "globex-external"})
    end

    test "bare string not equal -> false" do
      refute OIDC.external_claim?(%{"groups" => "globex-internal"})
    end

    test "claim missing entirely -> false" do
      refute OIDC.external_claim?(%{"sub" => "x", "email" => "e@x.io"})
    end

    test "malformed claim (map / number) -> false, no crash" do
      refute OIDC.external_claim?(%{"groups" => %{"nested" => true}})
      refute OIDC.external_claim?(%{"groups" => 42})
      refute OIDC.external_claim?(%{"groups" => nil})
    end

    test "non-map input -> false" do
      refute OIDC.external_claim?(nil)
      refute OIDC.external_claim?("groups")
    end

    test "no configured group -> false even if a matching claim is present" do
      original = Application.get_env(:platform, :oidc, [])

      try do
        Application.put_env(:platform, :oidc, Keyword.put(original, :external_group, nil))
        refute OIDC.external_claim?(%{"groups" => ["globex-external"]})
      after
        Application.put_env(:platform, :oidc, original)
      end
    end
  end

  # ADR 0053 (task 01a0d69d stage 3): Assent's Httpc adapter with no trust
  # store verifies against :certifi.cacerts(), compiled into certifi.beam, so an
  # install's own root (tls = internal) could never be trusted and /auth/login
  # answered 500. Measured on a throwaway VM: the install root was in CAStore's
  # file and in :public_key.cacerts_get(), and absent from :certifi.cacerts().
  describe "http_adapter/1 trust store" do
    test "prod configures the bare Httpc adapter (the value http_adapter/1 resolves)" do
      config = Config.Reader.read!(Path.expand("../../config/config.exs", __DIR__), env: :prod)

      assert get_in(config, [:platform, :oidc, :http_adapter]) == Assent.HTTPAdapter.Httpc
    end

    test "the bare Httpc adapter verifies against CAStore's file, the global trust store" do
      assert OIDC.http_adapter(Assent.HTTPAdapter.Httpc) ==
               {Assent.HTTPAdapter.Httpc, ssl: [cacertfile: CAStore.file_path()]}

      assert File.read!(CAStore.file_path()) =~ "-----BEGIN CERTIFICATE-----"
    end

    # CAStore asks the process that loads code, at every sign-in; it can be waiting for the
    # drive (task 01a2ad41). Mutant: asks each time -> red.
    test "where CAStore's file is, is looked up once" do
      key = {OIDC, :cacertfile}
      OIDC.http_adapter(Assent.HTTPAdapter.Httpc)
      file = :persistent_term.get(key)
      on_exit(fn -> :persistent_term.put(key, file) end)
      assert file == CAStore.file_path()

      :persistent_term.put(key, "/remembered.pem")

      assert OIDC.http_adapter(Assent.HTTPAdapter.Httpc) ==
               {Assent.HTTPAdapter.Httpc, ssl: [cacertfile: "/remembered.pem"]}
    end

    test "only the trust store is supplied, so Assent keeps peer and hostname verification" do
      {Assent.HTTPAdapter.Httpc, opts} = OIDC.http_adapter(Assent.HTTPAdapter.Httpc)

      # Assent.HTTPAdapter.Httpc adds verify: :verify_peer, a hostname
      # verify_fun and customize_hostname_check only when :verify_fun is absent.
      assert Keyword.keys(opts[:ssl]) == [:cacertfile]
    end

    test "any other configured adapter passes through unchanged" do
      assert OIDC.http_adapter({Assent.HTTPAdapter.Mint, []}) == {Assent.HTTPAdapter.Mint, []}
      assert OIDC.http_adapter(nil) == nil
    end
  end
end
