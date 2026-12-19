defmodule Platform.Chat.AttachmentStorage.BootCheckTest do
  use ExUnit.Case, async: false

  alias Platform.Chat.AttachmentStorage.BootCheck

  setup do
    root = Path.join(System.tmp_dir!(), "platform-bootcheck-test-#{Ecto.UUID.generate()}")
    prev = Application.get_env(:platform, :chat_attachments_root)
    Application.put_env(:platform, :chat_attachments_root, root)

    on_exit(fn ->
      File.rm_rf(root)

      if prev do
        Application.put_env(:platform, :chat_attachments_root, prev)
      else
        Application.delete_env(:platform, :chat_attachments_root)
      end
    end)

    {:ok, root: root}
  end

  describe "persistent_mount/2 (task 01a15070: the root sits below core-data, with no mount of its own)" do
    @container_mounts ["/", "/proc", "/dev", "/etc/hosts", "/data/platform", "/sys"]

    test "a parent mount counts: the installer mounts core-data at /data/platform" do
      assert BootCheck.persistent_mount("/data/platform/chat_uploads", @container_mounts) ==
               "/data/platform"
    end

    test "the root's own mount wins over a parent's" do
      assert BootCheck.persistent_mount(
               "/data/platform/chat_uploads/",
               ["/data/platform/chat_uploads" | @container_mounts]
             ) == "/data/platform/chat_uploads"
    end

    test "/ is the container layer, not a persistent mount" do
      assert BootCheck.persistent_mount("/data/platform/chat_uploads", ["/", "/proc", "/dev"]) ==
               nil
    end

    test "a sibling whose name only shares a prefix is not a parent" do
      assert BootCheck.persistent_mount("/data/platform/chat_uploads", ["/", "/data/plat"]) ==
               nil
    end
  end

  describe "the not-writable error names the operator's fix" do
    alias Platform.Chat.AttachmentStorage.Adapter.LocalDisk

    test "a root on the core-data volume gets the one-line chown" do
      fix = LocalDisk.core_data_fix("/data/platform/chat_uploads")

      assert fix =~
               "docker run --rm -v <install name>_core-data:/data/platform alpine chown 1000:1000 /data/platform /data/platform/chat_uploads"
    end

    test "a root elsewhere gets no core-data command" do
      assert LocalDisk.core_data_fix("/srv/chat_uploads") == ""
      assert LocalDisk.core_data_fix("/data/platformx/chat_uploads") == ""
    end
  end

  describe "init/1" do
    test "returns :ignore when storage is writable" do
      assert BootCheck.init(:ok) == :ignore
    end

    test "propagates the ensure_writable! raise when storage is broken" do
      # /dev/null is a char device; mkdir_p of a child path fails with
      # :enotdir for all users including root (vs. chmod which root bypasses).
      bad_root = "/dev/null/platform-bootcheck-boot-#{Ecto.UUID.generate()}"
      Application.put_env(:platform, :chat_attachments_root, bad_root)

      assert_raise RuntimeError, ~r/attachment storage is not writable/i, fn ->
        BootCheck.init(:ok)
      end
    end
  end
end
