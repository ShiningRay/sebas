require "spec"
require "file_utils"
require "json"
require "../../src/plugins/multi_file"
require "../../src/plugins/package"
require "../../src/plugins/service"
require "../../src/plugins/prelude"

# 受控多文件包（M4x 演进 P1，#25；plugin-evolution.md §二）。
# 覆盖 §2.5 验收：嵌套加载/依赖顺序/重复 require 幂等；绝对路径/穿越/
# 动态加载拒绝；多文件包与单文件包相同请求得到相同协议结果；静态闭包
# 安装期可见；升级/回滚语义不因多文件改变。
MF = ::Sebas::Plugins

private def mf_manifest(features : Array(String)) : String
  {
    schema_version: 1,
    id:             "multi",
    version:        "1.0.0",
    api_version:    "1",
    entrypoint:     "plugin.rb",
    features:       features,
  }.to_json
end

private def write_file(dir : Path, rel : String, content : String) : Nil
  p = dir / rel
  FileUtils.mkdir_p(p.parent)
  File.write(p, content, encoding: "UTF-8")
end

private def with_tmp(& : Path -> Nil) : Nil
  tmp = Path[Dir.tempdir, "sebas-p1-spec-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(tmp)
  begin
    yield tmp
  ensure
    FileUtils.rm_rf(tmp)
  end
end

describe "MultiFile（受控多文件包，演进 P1）" do
  it "静态解析：字面量 require_relative 提取、裸 require/load/eval/动态参数拒绝" do
    src = <<-RUBY # ameba:disable Style/HeredocEscape, Style/HeredocIndent
      require_relative "lib/ranking"
      require_relative 'lib/backends/remote'
      require "json"
      load path_from_payload
      eval payload_code
      require_relative whatever_variable
    RUBY
    reqs = ::Sebas::Plugins::MultiFile.parse_requires(src, "plugin.rb")
    reqs.relative.should eq(["lib/ranking", "lib/backends/remote"])
    msgs = reqs.violations.map(&.message).join("; ")
    msgs.should contain("bare require is forbidden")
    msgs.should contain("load is forbidden")
    msgs.should contain("eval is forbidden")
    msgs.should contain("non-literal argument")
    reqs.violations.size.should eq(4)
  end

  it "纯注释行的 require 字样不误报" do
    reqs = ::Sebas::Plugins::MultiFile.parse_requires("# require_relative \"x\"\n", "f.rb")
    reqs.ok?.should be_true
    reqs.relative.should be_empty
  end

  it "闭包：嵌套依赖拓扑序、重复 require 幂等（只内联一次）" do
    files = {
      "plugin.rb" => "require_relative \"lib/a\"\nrequire_relative \"lib/b\"\nENTRY",
      "lib/b.rb"  => "require_relative \"a\"\nLIB_B",
      "lib/a.rb"  => "LIB_A",
    } of String => String
    order = ::Sebas::Plugins::MultiFile.closure(files, "plugin.rb", Path["."])
    order.first(2).should eq(["lib/a.rb", "lib/b.rb"])
    order.last.should eq("plugin.rb")
    # a 被 b 与 entry 双重引用：拓扑序仍只出现一次（幂等）
    order.count("lib/a.rb").should eq(1)
  end

  it "闭包：缺失文件与成环拒绝" do
    missing = {"plugin.rb" => "require_relative \"lib/ghost\""} of String => String
    ex = expect_raises(::Sebas::Plugins::MultiFileError) { ::Sebas::Plugins::MultiFile.closure(missing, "plugin.rb", Path["."]) }
    ex.message.to_s.should contain("missing from package")

    cycle = {
      "plugin.rb" => "require_relative \"lib/a\"",
      "lib/a.rb"  => "require_relative \"../plugin\"",
    } of String => String
    expect_raises(::Sebas::Plugins::MultiFileError, "cycle") { ::Sebas::Plugins::MultiFile.closure(cycle, "plugin.rb", Path["."]) }
  end

  it "require 目标越界（.. 穿越）拒绝" do
    ex = expect_raises(::Sebas::Plugins::MultiFileError, "escapes package root") do
      ::Sebas::Plugins::MultiFile.resolve_require("lib/a.rb", "../../secret", Path["."])
    end
    ex.message.to_s.should contain("../../secret")
  end
end

describe "Package 多文件门控（演进 P1）" do
  it "声明 multi-file-v1：lib/**/*.rb 进包，spec/ examples/ 不进" do
    with_tmp do |tmp|
      src = tmp / "repo"
      write_file(src, "manifest.json", mf_manifest(["multi-file-v1"]))
      write_file(src, "plugin.rb", "require_relative \"lib/util\"\nENTRY")
      write_file(src, "lib/util.rb", "UTIL")
      write_file(src, "lib/deep/inner.rb", "INNER")
      write_file(src, "spec/util_spec.rb", "SPEC")
      write_file(src, "examples/demo.rb", "DEMO")
      write_file(src, "README.md", "doc")
      pkg = tmp / "m.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      names = ::Sebas::Plugins::Package.validate_names(pkg, multi_file: true)
      names.sort.should eq(["README.md", "lib/deep/inner.rb", "lib/util.rb", "manifest.json", "plugin.rb"])
    end
  end

  it "未声明 multi-file-v1：lib/ 出现即拒绝（不得静默猜测）" do
    with_tmp do |tmp|
      src = tmp / "src"
      write_file(src, "manifest.json", mf_manifest([] of String))
      write_file(src, "plugin.rb", "ENTRY")
      write_file(src, "lib/util.rb", "UTIL")
      pkg = tmp / "m.sebas-plugin"
      ex = expect_raises(::Sebas::Plugins::PackageError) { ::Sebas::Plugins::Package.pack(src, pkg) }
      ex.message.to_s.should contain("does not declare")
    end
  end

  it "lib/ 下非 .rb 文件不进包；未知特性 fail-closed" do
    with_tmp do |tmp|
      svc = ::Sebas::Plugins::PluginService.new(tmp / "data")
      src = tmp / "src"
      write_file(src, "manifest.json", mf_manifest(["multi-file-v1"]))
      write_file(src, "plugin.rb", "ENTRY")
      write_file(src, "lib/util.rb", "UTIL")
      write_file(src, "lib/notes.txt", "TXT")
      pkg = tmp / "m.sebas-plugin"
      ex_txt = expect_raises(::Sebas::Plugins::PackageError) { ::Sebas::Plugins::Package.pack(src, pkg) }
      ex_txt.message.to_s.should contain("lib/notes.txt")

      # 未知特性 fail-closed：pack 与 install 两侧都拒（一致性，#324 七轮）
      manifest_bad = {
        schema_version: 1,
        id:             "multi",
        version:        "1.0.0",
        api_version:    "1",
        entrypoint:     "plugin.rb",
        features:       ["multi-file-v1", "native-ext-v9"],
      }.to_json
      write_file(src, "manifest.json", manifest_bad)
      pkg_bad = tmp / "bad.sebas-plugin"
      ex_bad = expect_raises(::Sebas::Plugins::PackageError) { ::Sebas::Plugins::Package.pack(src, pkg_bad) }
      ex_bad.message.to_s.should contain("unsupported package features")
      # install 侧防线（纵深）：手工绕过 pack 构造带未知特性的包，安装仍拒
      manifest_bad = {
        schema_version: 1,
        id:             "multi",
        version:        "1.0.0",
        api_version:    "1",
        entrypoint:     "plugin.rb",
        features:       ["multi-file-v1", "native-ext-v9"],
      }.to_json
      Compress::Zip::Writer.open(pkg_bad) do |zip|
        zip.add("manifest.json", manifest_bad.to_slice)
        zip.add("plugin.rb", "ENTRY".to_slice)
      end
      ex = expect_raises(::Sebas::Plugins::InstallError) { svc.install(pkg_bad.to_s) }
      ex.message.to_s.should contain("unsupported package features")
    end
  end
end

describe "Installer 多文件（演进 P1）" do
  it "安装：闭包校验（缺依赖拒绝）+ VersionInfo 记录 features + 版本目录含 lib 树" do
    with_tmp do |tmp|
      svc = ::Sebas::Plugins::PluginService.new(tmp / "data")
      src = tmp / "src"
      write_file(src, "manifest.json", mf_manifest(["multi-file-v1"]))
      write_file(src, "plugin.rb", "require_relative \"lib/util\"\nENTRY")
      write_file(src, "lib/util.rb", "UTIL")
      pkg = tmp / "m.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      svc.install(pkg.to_s)
      rec = svc.installer.registry["multi"]
      rec.versions["1.0.0"].features.should eq(["multi-file-v1"])
      versions = svc.installer.installed_dir("multi") / "versions" / "1.0.0"
      File.read(versions / "lib" / "util.rb", encoding: "UTF-8").should eq("UTIL")

      # 缺依赖（lib/ghost.rb 未入包）→ 安装期闭包校验拒绝
      src2 = tmp / "src2"
      write_file(src2, "manifest.json", mf_manifest(["multi-file-v1"]).gsub("1.0.0", "1.1.0"))
      write_file(src2, "plugin.rb", "require_relative \"lib/ghost\"")
      pkg2 = tmp / "m2.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src2, pkg2)
      ex = expect_raises(::Sebas::Plugins::MultiFileError) { svc.install(pkg2.to_s) }
      ex.message.to_s.should contain("missing from package")
    end
  end

  it "升级/回滚语义不因多文件改变：配置与数据保留、失败保旧" do
    with_tmp do |tmp|
      svc = ::Sebas::Plugins::PluginService.new(tmp / "data")
      src = tmp / "src"
      write_file(src, "manifest.json", mf_manifest(["multi-file-v1"]))
      write_file(src, "plugin.rb", "ENTRY")
      write_file(src, "lib/util.rb", "UTIL")
      pkg = tmp / "m.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      svc.install(pkg.to_s)
      svc.enable("multi")
      config_file = tmp / "data" / "plugin-config" / "multi" / "settings.yaml"
      data_file = tmp / "data" / "plugin-data" / "multi" / "state.db"
      FileUtils.mkdir_p(config_file.parent)
      FileUtils.mkdir_p(data_file.parent)
      File.write(config_file, "k: v", encoding: "UTF-8")
      File.write(data_file, "state", encoding: "UTF-8")
      # 升级 1.1.0（多文件）
      write_file(src, "manifest.json", mf_manifest(["multi-file-v1"]).sub("1.0.0", "1.1.0"))
      write_file(src, "lib/v11.rb", "V11")
      pkg11 = tmp / "m11.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg11)
      svc.upgrade("multi", pkg11.to_s)
      File.read(config_file, encoding: "UTF-8").should eq("k: v")
      File.read(data_file, encoding: "UTF-8").should eq("state")
      svc.installer.registry["multi"].active_version.should eq("1.0.0")
      svc.activate("multi", "1.1.0")
      svc.installer.registry["multi"].active_version.should eq("1.1.0")
      # 回滚到 1.0.0（同 data_schema）成功
      svc.rollback("multi", "1.0.0")
      svc.installer.registry["multi"].active_version.should eq("1.0.0")
    end
  end
end

describe "多文件 vs 单文件协议等价（§2.5）" do
  it "相同请求得到相同协议结果（真实 CRuby 执行合成程序）" do
    ruby = Process.find_executable("ruby")
    pending "需要 ruby" unless ruby

    with_tmp do |tmp|
      entry_single = <<-RUBY # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        on_action "run" do |payload|
          "t:" + payload["x"].to_s
        end
      RUBY
      entry_multi = <<-RUBY # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        require_relative "lib/util"
        on_action "run" do |payload|
          Util.transform(payload["x"])
        end
      RUBY
      lib_util = <<-RUBY # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        module Util
          def self.transform(v)
            "t:" + v.to_s
          end
        end
      RUBY

      single_program = ::Sebas::Plugins::Prelude.compose(entry_single)
      multi_program = ::Sebas::Plugins::Prelude.compose(
        ::Sebas::Plugins::MultiFile.strip_requires(entry_multi),
        [{"lib/util.rb", lib_util}]
      )

      # sebas stdio 替身：sebas_read/sebas_print 由 mruby-sebas-stdio 提供，
      # CRuby 侧用 shim 文件等价实现（读一行 stdin / 写协议行）
      shim = tmp / "sebas_stdio_shim.rb"
      File.write(shim, <<-RUBY, encoding: "UTF-8") # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        def sebas_read
          $stdin.gets
        end

        def sebas_print(s)
          $stdout.puts s
        end
      RUBY

      request = JSON.build do |json|
        json.object do
          json.field("protocol_version", 1)
          json.field("request_id", "req-1")
          json.field("plugin_id", "multi")
          json.field("action", "run")
          json.field("payload") { json.object { json.field("x", "hello") } }
          json.field("config", JSON.parse("{}"))
          json.field("context", JSON.parse("{}"))
        end
      end

      results = [single_program, multi_program].map do |program|
        path = tmp / "prog-#{Random::Secure.hex(4)}.rb"
        File.write(path, program, encoding: "UTF-8")
        out_io = IO::Memory.new
        proc = Process.new(ruby.as(String), ["-r", shim.to_s, "-rjson", path.to_s],
          input: Process::Redirect::Pipe, output: out_io, error: Process::Redirect::Inherit)
        proc.input.puts request
        proc.input.close
        status = proc.wait
        File.delete(path)
        status.success?.should be_true
        frame = JSON.parse(out_io.to_s.lines.reject(&.blank?).last)
        frame["ok"].should be_true
        frame["value"].as_s
      end
      results[0].should eq(results[1])
      results[0].should eq("t:hello")
    end
  end
end
