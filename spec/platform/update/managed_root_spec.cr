require "spec"
require "file_utils"
require "../../../src/platform/update/managed_root"
require "../../../src/platform/update/state_store"

# E1 受管根正负判定矩阵（self-update.md §4.1）：源码 checkout / 未登记目录 /
# 非 user root / 缺 current / 权限过宽逐项按拒绝码拒绝。
def fresh_managed_root(install_id : String = "11111111-1111-4111-8111-111111111111")
  root = Path[Dir.tempdir, "sebas-managed-root-spec", "#{Random::Secure.hex(6)}"]
  FileUtils.mkdir_p(root / "versions" / "0.10.0")
  FileUtils.mkdir_p(root / "updates")
  marker = ::Sebas::Platform::Update::ManagedRoot::InstallMarker.new(
    schema_version: ::Sebas::Platform::Update::ManagedRoot::MARKER_SCHEMA_VERSION,
    install_id: install_id, root_kind: "user",
    protocol: ::Sebas::Platform::Update::ManagedRoot::MARKER_PROTOCOL, created_at: "2027-01-02T00:00:00Z")
  File.write(root / "install.json", marker.to_json)
  root
end

def write_current(root : Path, install_id : String = "11111111-1111-4111-8111-111111111111")
  ::Sebas::Platform::Update::StateStore.write_current(root, ::Sebas::Platform::Update::StateStore::CurrentState.new(
    schema_version: 1, install_id: install_id, version: "0.10.0",
    platform: "linux_x86_64", asset_sha256: "a" * 64,
    db_target_schema: 26, confirmed_at: "2027-01-02T00:00:00Z"))
end

def exe_in(root : Path, version_dir : String = "0.10.0") : String
  # 写入与返回必须同一文件名：Windows 平台可执行文件带 .exe（实测教训：
  # 写 sebas 返回 sebas.exe 会让 File.file? 落空）。
  exe_name = {% if flag?(:windows) %} "sebas.exe" {% else %} "sebas" {% end %}
  exe = root / "versions" / version_dir / exe_name
  FileUtils.mkdir_p(File.dirname(exe))
  File.write(exe, "binary")
  exe.to_s
end

module Sebas
  module Platform
    module Update
      describe ManagedRoot do
        it "resolves SEBAS_MANAGED_ROOT when absolute" do
          root = fresh_managed_root
          ManagedRoot.resolve(env: {"SEBAS_MANAGED_ROOT" => root.to_s}).should eq(root)
        end

        it "rejects a relative SEBAS_MANAGED_ROOT" do
          expect_raises(UpdateError, "absolute") do
            ManagedRoot.resolve(env: {"SEBAS_MANAGED_ROOT" => "relative/managed"})
          end
        end

        it "defaults to <home>/managed" do
          home = Path[Dir.tempdir, "sebas-home-spec", Random::Secure.hex(4)]
          ManagedRoot.resolve(env: {} of String => String, home: home).should eq(home / "managed")
        end

        it "accepts a complete managed install (positive matrix row)" do
          root = fresh_managed_root
          write_current(root)
          marker = ManagedRoot.verify_installable(root, exec_path: exe_in(root))
          marker.install_id.should eq("11111111-1111-4111-8111-111111111111")
        end

        it "rejects a missing marker as unmanaged_install" do
          root = fresh_managed_root
          File.delete(root / "install.json")
          write_current(root)
          expect_raises(UpdateError, "unmanaged_install") do
            ManagedRoot.verify_installable(root, exec_path: exe_in(root))
          end
        end

        it "rejects a corrupt marker as unmanaged_install" do
          root = fresh_managed_root
          File.write(root / "install.json", "{ broken json")
          expect_raises(UpdateError, "unmanaged_install") do
            ManagedRoot.verify_installable(root, exec_path: exe_in(root))
          end
        end

        it "rejects unknown keys in the marker" do
          root = fresh_managed_root
          raw = File.read(root / "install.json").sub("\"protocol\"", "\"protocol_x\"")
          File.write(root / "install.json", raw)
          expect_raises(UpdateError, "unmanaged_install") do
            ManagedRoot.verify_installable(root, exec_path: exe_in(root))
          end
        end

        it "rejects non-user root_kind as unsupported_install" do
          root = fresh_managed_root
          raw = File.read(root / "install.json").sub("\"root_kind\":\"user\"", "\"root_kind\":\"system\"")
          File.write(root / "install.json", raw)
          expect_raises(UpdateError, "unsupported_install") do
            ManagedRoot.verify_installable(root, exec_path: exe_in(root))
          end
        end

        it "rejects an executable outside versions/ as unsupported_install" do
          root = fresh_managed_root
          write_current(root)
          expect_raises(UpdateError, "unsupported_install") do
            ManagedRoot.verify_installable(root, exec_path: "/usr/local/bin/sebas")
          end
        end

        it "rejects a non-semver version directory as unsupported_install" do
          root = fresh_managed_root
          write_current(root)
          expect_raises(UpdateError, "unsupported_install") do
            ManagedRoot.verify_installable(root, exec_path: exe_in(root, "notasemver"))
          end
        end

        it "rejects missing current.json as unmanaged_install" do
          root = fresh_managed_root
          expect_raises(UpdateError, "unmanaged_install") do
            ManagedRoot.verify_installable(root, exec_path: exe_in(root))
          end
        end

        it "rejects install_id mismatch as state_corrupt" do
          root = fresh_managed_root
          write_current(root, install_id: "99999999-9999-4999-8999-999999999999")
          expect_raises(UpdateError, "state_corrupt") do
            ManagedRoot.verify_installable(root, exec_path: exe_in(root))
          end
        end

        it "rejects group/world-writable marker as insecure_permissions" do
          # POSIX 专属负例；Windows 不伪造 ACL 校验。
          {% if flag?(:unix) %}
            root = fresh_managed_root
            write_current(root)
            File.chmod(root / "install.json", 0o664)
            expect_raises(UpdateError, "insecure_permissions") do
              ManagedRoot.verify_installable(root, exec_path: exe_in(root))
            end
          {% end %}
        end

        it "reports the platform matrix closed set" do
          Update.supported_platform?("linux_x86_64").should be_true
          Update.supported_platform?("windows_x86_64").should be_true
          Update.supported_platform?("macos_arm64").should be_false
          Update.supported_platform?("linux_aarch64").should be_false
        end

        it "never reports macOS as linux (darwin is unix too; M13-WP2 fix)" do
          {% if flag?(:darwin) %}
            Update.platform_id.should start_with("macos_")
            Update.supported_platform?(Update.platform_id).should be_false
          {% else %}
            Update.platform_id.should_not start_with("macos_")
          {% end %}
        end
      end

      # 可比形态归一化（pr-audit-service 对 #1341 的 Minor 建议按证据落地）：
      # POSIX 保留合法文件名字符 '\'；任意长度连续斜杠折净；前导 '//' 保留。
      describe "ManagedRoot.comparable" do
        it "collapses runs of three or more separators in one pass" do
          ManagedRoot.comparable("a///b////c").should eq("a/b/c")
        end

        it "preserves a leading double slash (UNC / implementation-defined prefix)" do
          ManagedRoot.comparable("//srv///share//x").should eq("//srv/share/x")
        end

        it "handles separators per platform semantics" do
          {% if flag?(:windows) %}
            ManagedRoot.comparable("C:\\Root\\versions\\0.10.0\\SEBAS.EXE").should eq("c:/root/versions/0.10.0/sebas.exe")
          {% else %}
            # POSIX：'\' 是合法文件名字符，不得被改写
            ManagedRoot.comparable("/home/we\\ird/versions/0.10.0").should eq("/home/we\\ird/versions/0.10.0")
          {% end %}
        end
      end
    end
  end
end
