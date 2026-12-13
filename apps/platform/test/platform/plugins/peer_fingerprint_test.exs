defmodule Platform.Plugins.PeerFingerprintTest do
  @moduledoc """
  `Platform.Plugins.Peer.fingerprint_files/1` was extracted from
  `fingerprint/1` (task 01a26674 stage 1) so the plugin directory's digest is
  byte-identical to the fingerprint a node computes over a folder. These
  tests pin both: the two agree over the same files, and the value itself
  has not changed (a golden digest computed independently of this code).
  """

  use ExUnit.Case, async: true

  alias Platform.Plugins.Peer

  @files %{
    "lib/notes/extension.ex" =>
      "defmodule Plugins.Notes.Extension do\n  def version, do: \"0.1.0\"\nend\n",
    "README.md" => "# Notes\n",
    "assets/app.css" => ".a{}\n"
  }

  # SHA-256 over, in path byte order, <<byte_size(path)::64, path>> then
  # <<byte_size(content)::64, content>> for each file of @files.
  @golden "7ee3993020f39217c1054859f287877fa19aeef1793a9760079bfddaca45962c"

  setup do
    dir = Platform.TestTemp.mkdir!("plugin-fingerprint")
    on_exit(fn -> File.rm_rf!(dir) end)

    for {rel, content} <- @files do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    %{dir: dir}
  end

  test "fingerprint/1 of a folder equals fingerprint_files/1 of the same files", %{dir: dir} do
    assert Peer.fingerprint(dir) == Peer.fingerprint_files(Enum.to_list(@files))
  end

  test "the fingerprint value is unchanged by the extraction", %{dir: dir} do
    assert Peer.fingerprint(dir) == @golden
    assert Peer.fingerprint_files(Enum.to_list(@files)) == @golden
  end

  test "fingerprint_files/1 does not depend on input order" do
    files = Enum.to_list(@files)
    assert Peer.fingerprint_files(Enum.reverse(files)) == Peer.fingerprint_files(files)
  end

  test "an empty folder and an empty list both give nil" do
    empty = Platform.TestTemp.mkdir!("plugin-fingerprint-empty")
    on_exit(fn -> File.rm_rf!(empty) end)

    assert Peer.fingerprint(empty) == nil
    assert Peer.fingerprint_files([]) == nil
  end

  test "a symbolic link in the folder is still skipped", %{dir: dir} do
    before = Peer.fingerprint(dir)
    File.ln_s!(Path.join(dir, "README.md"), Path.join(dir, "link.md"))
    assert Peer.fingerprint(dir) == before
  end
end
