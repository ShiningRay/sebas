require "spec"
require "json"
require "file_utils"
require "../../../src/sebas"

WP4CLI_STORE = ::Sebas::Platform::Update::StateStore

def wp4cli_home(with_install : Bool = true, current : String? = "0.10.0",
                pending_phase : String? = nil, last_check : Bool = false) : Path
  home = Path[Dir.tempdir, "sebas-update-cli", Random::Secure.hex(6)]
  managed = home / "managed"
  FileUtils.mkdir_p(managed / "updates")
  if with_install
    File.write(managed / "install.json", {
      "schema_version" => 1, "install_id" => "11111111-1111-4111-8111-111111111111",
      "root_kind" => "user", "protocol" => 1, "created_at" => "2027-01-02T00:00:00Z",
    }.to_json)
  end
  if version = current
    WP4CLI_STORE.write_current(managed, ::Sebas::Platform::Update::StateStore::CurrentState.new(
      schema_version: 1, install_id: "11111111-1111-4111-8111-111111111111", version: version,
      platform: "linux_x86_64", asset_sha256: "a" * 64, db_target_schema: 26,
      confirmed_at: "2027-01-02T00:00:00Z"))
  end
  if phase = pending_phase
    WP4CLI_STORE.write_pending(managed, ::Sebas::Platform::Update::StateStore::PendingState.new(
      schema_version: 1, attempt_id: "att-1", target_version: "0.11.0", target_platform: "linux_x86_64",
      manifest_sha256: "m" * 64, asset_sha256: "b" * 64, db_target_schema: 26,
      db_rollback_ok_to: [] of Int32, phase: phase, attempts: 1, max_attempts: 2,
      error: nil, updated_at: "2027-01-02T00:00:00Z"))
  end
  if last_check
    WP4CLI_STORE.write_last_check(managed, ::Sebas::Platform::Update::StateStore::LastCheck.new(
      1, "2027-01-02T01:00:00Z", "0.10.0", "0.11.0", "stable", true))
  end
  home
end

def wp4cli_run(home : Path, argv : Array(String)) : {Int32, String, String}
  old_home = ENV["SEBAS_HOME"]?
  old_root = ENV["SEBAS_MANAGED_ROOT"]?
  begin
    ENV["SEBAS_HOME"] = home.to_s
    ENV.delete("SEBAS_MANAGED_ROOT")
    stdout_buf = IO::Memory.new
    stderr_buf = IO::Memory.new
    code = ::Sebas::Platform::CLI.run(argv, IO::Memory.new, stdout_buf, stderr_buf)
    {code, stdout_buf.to_s, stderr_buf.to_s}
  ensure
    if old_home
      ENV["SEBAS_HOME"] = old_home
    else
      ENV.delete("SEBAS_HOME")
    end
    if old_root
      ENV["SEBAS_MANAGED_ROOT"] = old_root
    else
      ENV.delete("SEBAS_MANAGED_ROOT")
    end
  end
end

module Sebas
  describe "sebas update CLI (M13-WP4 #1144, §9 / E15)" do
    it "rejects missing/unknown subcommands and unsupported args with exit 2; --help exits 0" do
      home = wp4cli_home
      begin
        wp4cli_run(home, ["update"])[0].should eq(2)
        wp4cli_run(home, ["update", "bogus"])[0].should eq(2)
        wp4cli_run(home, ["update", "status", "--bogus"])[0].should eq(2)
        wp4cli_run(home, ["update", "status", "--config"])[0].should eq(2)
        code, stdout_text, _ = wp4cli_run(home, ["update", "--help"])
        code.should eq(0)
        stdout_text.should contain("sebas update status")
      ensure
        FileUtils.rm_rf(home)
      end
    end

    it "status --json projects local current/pending/last_check without network" do
      home = wp4cli_home(pending_phase: "staged", last_check: true)
      begin
        code, stdout_text, _ = wp4cli_run(home, ["update", "status", "--json"])
        code.should eq(0)
        payload = JSON.parse(stdout_text)
        payload["managed_root"].as_s.should contain("managed")
        payload["current"]["version"].as_s.should eq("0.10.0")
        payload["pending"]["phase"].as_s.should eq("staged")
        payload["pending"]["target_version"].as_s.should eq("0.11.0")
        payload["last_check"]["latest_version"].as_s.should eq("0.11.0")
        payload["last_check"]["available"].as_bool.should be_true

        hcode, hout, _ = wp4cli_run(home, ["update", "status"])
        hcode.should eq(0)
        hout.should contain("pending: staged 0.11.0")
        hout.should contain("last_check:")
      ensure
        FileUtils.rm_rf(home)
      end
    end

    it "status fails with exit 1 on unmanaged home and exit 3 on corrupt state" do
      unmanaged = wp4cli_home(with_install: false)
      begin
        code, stdout_text, _ = wp4cli_run(unmanaged, ["update", "status", "--json"])
        code.should eq(1)
        JSON.parse(stdout_text)["code"].as_s.should eq("unmanaged_install")
      ensure
        FileUtils.rm_rf(unmanaged)
      end
      corrupt = wp4cli_home
      begin
        File.write(corrupt / "managed" / "updates" / "current.json", "{bad json")
        code, stdout_text, _ = wp4cli_run(corrupt, ["update", "status", "--json"])
        code.should eq(3)
        JSON.parse(stdout_text)["code"].as_s.should eq("state_corrupt")
      ensure
        FileUtils.rm_rf(corrupt)
      end
    end

    it "apply exits 3 when pending is blocked_schema_incompatible; check on unmanaged exits 1" do
      blocked = wp4cli_home(pending_phase: "blocked_schema_incompatible")
      begin
        code, stdout_text, _ = wp4cli_run(blocked, ["update", "apply", "--json"])
        code.should eq(3)
        JSON.parse(stdout_text)["code"].as_s.should eq("blocked_schema_incompatible")
      ensure
        FileUtils.rm_rf(blocked)
      end
      unmanaged = wp4cli_home(with_install: false)
      begin
        code, stdout_text, _ = wp4cli_run(unmanaged, ["update", "check", "--json"])
        code.should eq(1)
        JSON.parse(stdout_text)["code"].as_s.should eq("unmanaged_install")
      ensure
        FileUtils.rm_rf(unmanaged)
      end
    end
  end
end
