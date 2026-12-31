defmodule PlatformWeb.StaticDirTest do
  # Not async: it changes where every test's static files come from.
  use PlatformWeb.ConnCase, async: false

  @moduletag :tmp_dir

  setup do
    key = {PlatformWeb, :static_dir}
    before = :persistent_term.get(key, nil)

    on_exit(fn ->
      if before, do: :persistent_term.put(key, before), else: :persistent_term.erase(key)
    end)

    :persistent_term.erase(key)
    %{key: key}
  end

  test "a static file comes from the app's priv/static", %{conn: conn, key: key} do
    dir = Application.app_dir(:platform, "priv/static")
    assert response(get(conn, "/robots.txt"), 200) == File.read!(Path.join(dir, "robots.txt"))
    assert :persistent_term.get(key) == dir
  end

  # Every static file asked the process that loads code where the app is, and that process
  # can be waiting for the drive (task 01a2ad41). Mutants: the endpoint says
  # `from: :platform` -> red; `static_dir/0` looks each time -> red.
  test "the directory is looked up once", %{conn: conn, key: key, tmp_dir: tmp} do
    :persistent_term.put(key, tmp)
    File.write!(Path.join(tmp, "robots.txt"), "from the remembered directory")

    assert response(get(conn, "/robots.txt"), 200) == "from the remembered directory"
  end
end
