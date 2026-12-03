require "spec"
require "file_utils"
require "./env_file_loader"

# `.env.test` 加载器自身的测试（#86 的 B 方案：只服务 spec，不进生产入口）。
#
# 注意：本文件会临时改写进程 ENV，所有用例都在结束后恢复，避免污染其他 spec。
private def with_env(key : String, value : String?, &)
  previous = ENV[key]?
  ENV.delete(key) if ENV.has_key?(key)
  ENV[key] = value.as(String) if value
  begin
    yield
  ensure
    ENV.delete(key) if ENV.has_key?(key)
    ENV[key] = previous.as(String) if previous
  end
end

private def with_env_file(content : String, &)
  dir = File.join(Dir.tempdir, "sebas-env-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(dir)
  begin
    File.write(File.join(dir, SpecEnv::ENV_FILE), content)
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe SpecEnv do
  describe ".parse_line" do
    it "解析普通赋值、export 前缀与两侧引号" do
      SpecEnv.parse_line("A=1").should eq({"A", "1"})
      SpecEnv.parse_line("export B=2").should eq({"B", "2"})
      SpecEnv.parse_line("C=\"hello world\"").should eq({"C", "hello world"})
      SpecEnv.parse_line("D='single'").should eq({"D", "single"})
    end

    it "忽略空行、注释与不含等号的行" do
      SpecEnv.parse_line("").should be_nil
      SpecEnv.parse_line("   ").should be_nil
      SpecEnv.parse_line("# A=1").should be_nil
      SpecEnv.parse_line("JUST_TEXT").should be_nil
    end

    it "拒绝不合法的键名" do
      SpecEnv.parse_line("1A=x").should be_nil
      SpecEnv.parse_line("A-B=x").should be_nil
      SpecEnv.parse_line("=x").should be_nil
    end

    it "保留空值（显式置空与「未定义」不同）" do
      SpecEnv.parse_line("EMPTY=").should eq({"EMPTY", ""})
    end
  end

  describe ".load_test" do
    it "把文件里的键灌进 ENV 并返回键名" do
      with_env("CI", nil) do
        with_env("SEBAS_SPEC_A", nil) do
          with_env_file("SEBAS_SPEC_A=filled\n# 注释\n") do |dir|
            loaded = SpecEnv.load_test(dir)
            loaded.should eq(["SEBAS_SPEC_A"])
            ENV["SEBAS_SPEC_A"].should eq("filled")
          end
        end
      end
    end

    it "不覆盖进程里已有的同名变量" do
      with_env("CI", nil) do
        with_env("SEBAS_SPEC_B", "from-env") do
          with_env_file("SEBAS_SPEC_B=from-file\n") do |dir|
            SpecEnv.load_test(dir).should be_empty
            ENV["SEBAS_SPEC_B"].should eq("from-env")
          end
        end
      end
    end

    it "文件不存在时什么也不做" do
      dir = File.join(Dir.tempdir, "sebas-env-missing-#{Random::Secure.hex(6)}")
      SpecEnv.load_test(dir).should be_empty
    end

    it "CI 环境下一律跳过（防止误提交的凭据被 CI 使用）" do
      with_env("SEBAS_SPEC_C", nil) do
        with_env("CI", "true") do
          with_env_file("SEBAS_SPEC_C=leak\n") do |dir|
            SpecEnv.load_test(dir).should be_empty
            ENV.has_key?("SEBAS_SPEC_C").should be_false
          end
        end
      end
    end
  end
end
