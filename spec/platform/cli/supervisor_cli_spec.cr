require "spec"
require "file_utils"
require "../../../src/sebas"

module Sebas
  describe "sebas supervisor CLI (M13-WP3 #1143, E7)" do
    it "rejects unsupported arguments with exit 2 and starts nothing" do
      stdout_buf = IO::Memory.new
      err = IO::Memory.new
      code = Platform::CLI.run(["supervisor", "--bogus"], IO::Memory.new, stdout_buf, err)
      code.should eq(2)
      stdout_buf.to_s.should eq("")
    end

    it "rejects positional arguments and missing option values with exit 2" do
      [["supervisor", "gateway"], ["supervisor", "--config"], ["supervisor", "--env-file"]].each do |argv|
        Platform::CLI.run(argv, IO::Memory.new, IO::Memory.new, IO::Memory.new).should eq(2)
      end
    end

    it "prints usage for --help and exits 0" do
      stdout_buf = IO::Memory.new
      code = Platform::CLI.run(["supervisor", "--help"], IO::Memory.new, stdout_buf, IO::Memory.new)
      code.should eq(0)
      stdout_buf.to_s.should contain("sebas supervisor")
    end

    it "fails loud without starting a child when the managed install marker is missing" do
      home = Path[Dir.tempdir, "sebas-supervisor-cli", Random::Secure.hex(4)]
      FileUtils.mkdir_p(home)
      old_home = ENV["SEBAS_HOME"]?
      old_root = ENV["SEBAS_MANAGED_ROOT"]?
      begin
        ENV["SEBAS_HOME"] = home.to_s
        ENV.delete("SEBAS_MANAGED_ROOT")
        code = Platform::CLI.run(["supervisor"], IO::Memory.new, IO::Memory.new, IO::Memory.new)
        code.should eq(1)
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
        FileUtils.rm_rf(home)
      end
    end
  end
end
