require "spec"
require "file_utils"
require "../../../src/platform/config/env"

# `.env` 解析与覆盖层（#223）。全部用例用唯一前缀的临时 env 键并在
# ensure 里恢复，不依赖开发者真实 ~/.sebas/.env，也不读取真实进程环境
# 中的同名键。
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

module Sebas
  module Platform
    module Config
      module Env
        describe Env do
          describe ".parse" do
            it "解析普通赋值、export 前缀、单/双引号与注释" do
              result = Env.parse(<<-ENV_FILE)
                # comment
                A=1
                export B=2
                C="hello world"
                D='single'
                E=value # 行内注释是值的一部分（首版不做行内注释剥离）
                ENV_FILE
              result.problems.should be_empty
              result.entries["A"].should eq("1")
              result.entries["B"].should eq("2")
              result.entries["C"].should eq("hello world")
              result.entries["D"].should eq("single")
              result.entries["E"].should eq("value # 行内注释是值的一部分（首版不做行内注释剥离）")
            end

            it "容忍 CRLF、BOM 与空值；后者覆盖前者（shell source 语义）" do
              content = "\xEF\xBB\xBFA=first\r\nA=second\r\nEMPTY=\r\n"
              result = Env.parse(content)
              result.problems.should be_empty
              result.entries["A"].should eq("second")
              result.entries["EMPTY"].should eq("")
            end

            it "坏行带行号报告，值不进 problems" do
              result = Env.parse("OK=1\nJUST_TEXT\n1BAD=x\nSECRET=should-not-leak\n")
              result.entries["OK"].should eq("1")
              result.entries["SECRET"].should eq("should-not-leak")
              result.problems.size.should eq(2)
              result.problems[0].should contain("line 2")
              result.problems[1].should contain("line 3")
              result.problems.join.should_not contain("should-not-leak")
            end
          end

          describe "Overlay" do
            it "真实 ENV 优先：shell 已有的键不被 .env 覆盖，也不被撤销" do
              shell_key = "SEBAS_SPEC_ENV_SHELL_#{Random::Secure.hex(4).upcase}"
              with_env(shell_key, "from-shell") do
                overlay = Overlay.new
                overlay.load({shell_key => "from-dotenv"})
                ENV[shell_key].should eq("from-shell")
                overlay.injected_keys.includes?(shell_key).should be_false

                overlay.swap({} of String => String)
                ENV[shell_key].should eq("from-shell")
              end
            end

            it "换层：删除上一轮注入且本轮消失的键，新键注入，改值生效" do
              key_a = "SEBAS_SPEC_ENV_A_#{Random::Secure.hex(4).upcase}"
              key_b = "SEBAS_SPEC_ENV_B_#{Random::Secure.hex(4).upcase}"
              with_env(key_a, nil) do
                with_env(key_b, nil) do
                  overlay = Overlay.new
                  overlay.load({key_a => "one"})
                  ENV[key_a].should eq("one")

                  overlay.swap({key_b => "two"})
                  ENV.has_key?(key_a).should be_false
                  ENV[key_b].should eq("two")

                  overlay.swap({key_b => "three"})
                  ENV[key_b].should eq("three")
                end
              end
            end

            it "lookup：真实 ENV > 候选层；已注入键不被上一轮值冒充 shell 值" do
              shell_key = "SEBAS_SPEC_ENV_LOOKUP_SHELL_#{Random::Secure.hex(4).upcase}"
              injected_key = "SEBAS_SPEC_ENV_LOOKUP_#{Random::Secure.hex(4).upcase}"
              with_env(shell_key, "shell") do
                with_env(injected_key, nil) do
                  overlay = Overlay.new
                  overlay.load({injected_key => "old"})
                  lookup = overlay.lookup({injected_key => "new", shell_key => "dotenv"})
                  lookup.call(shell_key).should eq("shell")
                  lookup.call(injected_key).should eq("new")
                  lookup.call("SEBAS_SPEC_ENV_ABSENT_#{Random::Secure.hex(4).upcase}").should be_nil
                end
              end
            end

            it "snapshot/restore 支持失败整体回滚" do
              key = "SEBAS_SPEC_ENV_RESTORE_#{Random::Secure.hex(4).upcase}"
              with_env(key, nil) do
                overlay = Overlay.new
                overlay.load({key => "v1"})
                snapshot = overlay.snapshot
                overlay.swap({key => "v2"})
                ENV[key].should eq("v2")
                overlay.restore(snapshot)
                ENV[key].should eq("v1")
              end
            end
          end

          describe ".parse_file / .resolve_path" do
            it "文件不存在返回 nil；存在则解析" do
              dir = Path[Dir.tempdir, "sebas-env-spec", Random::Secure.hex(4)]
              Dir.mkdir_p(dir)
              begin
                Env.parse_file(dir / ".env").should be_nil
                File.write(dir / ".env", "A=1\n")
                parsed = Env.parse_file(dir / ".env")
                parsed.should_not be_nil
                parsed.try(&.entries["A"]?).should eq("1")
              ensure
                FileUtils.rm_rf(dir)
              end
            end

            it "路径解析：显式 > SEBAS_ENV_FILE > <home>/.env" do
              # 不用 /tmp 字面量：Windows 上它是跨盘符根相对路径，会被
              # expand 成当前盘符下的 D:\tmp\...（三平台可移植口径）。
              base = Path[Dir.tempdir, "sebas-env-resolve-#{Random::Secure.hex(4)}"]
              home = base / "home"
              explicit = base / "explicit.env"
              from_env = base / "from-env.env"
              Env.resolve_path(home, explicit.to_s, {"SEBAS_ENV_FILE" => from_env.to_s})
                .should eq(explicit)
              Env.resolve_path(home, nil, {"SEBAS_ENV_FILE" => from_env.to_s})
                .should eq(from_env)
              Env.resolve_path(home, nil, {} of String => String)
                .should eq(home / ".env")
            end
          end
        end
      end
    end
  end
end
