require "spec"
require "file_utils"
require "../../src/admin/ipc/session_query"

# 会话查询单元面（M6.7-WP2，契约 fork-join-lifecycle.md §4.2 / §4.3）：
# 覆盖过滤表达式解析的全矩阵与归档回放的保序/报错/越界拒绝。
# 端到端（sessions.list / sessions.read 走 IPC）在 spec/admin/ipc_spec.cr。
module Sebas
  alias Parser = Admin::IPC::SessionFilterParser
  alias Archive = Admin::IPC::SessionArchive
  alias ArchiveUnavailable = Admin::IPC::ArchiveUnavailable

  # 从 JSON 文本构造字段值：既覆盖字符串形式也覆盖数组形式
  def self.field(json : String) : JSON::Any
    JSON.parse(json)
  end

  def self.parse_status(json : String?) : Admin::IPC::SessionFilter?
    Parser.parse(json.nil? ? nil : field(json), "status", Parser::STATUSES)
  end

  def self.parse_kind(json : String) : Admin::IPC::SessionFilter?
    Parser.parse(field(json), "kind", Parser::KINDS)
  end

  describe "会话过滤表达式解析（§4.2）" do
    describe "缺省与全量" do
      it "未传字段返回 nil（由调用方套默认 active+dormant）" do
        parse_status(nil).should be_nil
      end

      it "`*` 表示不限，包含集为 nil" do
        filter = parse_status(%("*")).should_not be_nil
        filter.includes.should be_nil
        filter.excludes.should be_empty
      end

      it "`*` 与具体值混用一律拒绝（语义不明）" do
        expect_raises(ArgumentError, /cannot combine/) { parse_status(%("*,active")) }
        expect_raises(ArgumentError, /cannot combine/) { parse_status(%(["*", "active"])) }
      end
    end

    describe "包含集" do
      it "逗号分隔字符串" do
        filter = parse_status(%("active,dormant")).should_not be_nil
        filter.includes.should eq(["active", "dormant"])
        filter.excludes.should be_empty
      end

      it "数组形式与字符串等价" do
        filter = parse_status(%(["active", "dormant"])).should_not be_nil
        filter.includes.should eq(["active", "dormant"])
      end

      it "单值 archived 只取归档" do
        filter = parse_status(%("archived")).should_not be_nil
        filter.includes.should eq(["archived"])
      end

      it "逗号两侧空白被容忍" do
        filter = parse_status(%(" active , dormant ")).should_not be_nil
        filter.includes.should eq(["active", "dormant"])
      end
    end

    describe "排除集" do
      it "只有排除项时包含集为 nil（不限）" do
        filter = parse_kind(%("!fork_child")).should_not be_nil
        filter.includes.should be_nil
        filter.excludes.should eq(["fork_child"])
      end

      it "包含与排除可组合（先取集再减集）" do
        filter = parse_status(%("active,dormant,!dormant")).should_not be_nil
        filter.includes.should eq(["active", "dormant"])
        filter.excludes.should eq(["dormant"])
      end
    end

    describe "非法输入一律拒绝（不静默回退默认）" do
      it "未知状态名" do
        expect_raises(ArgumentError, /must be one of/) { parse_status(%("joined")) }
      end

      it "未知 kind" do
        expect_raises(ArgumentError, /must be one of/) { parse_kind(%("system")) }
      end

      it "`!` 后无值" do
        expect_raises(ArgumentError, /element after/) { parse_status(%("!")) }
      end

      it "空字符串与空数组" do
        expect_raises(ArgumentError, /must not be empty/) { parse_status(%("")) }
        expect_raises(ArgumentError, /must not be empty/) { parse_status("[]") }
      end

      it "数组元素非字符串" do
        expect_raises(ArgumentError, /must be strings/) { parse_status("[1]") }
      end

      it "非字符串非数组类型" do
        expect_raises(ArgumentError, /string or an array/) { parse_status("1") }
      end
    end
  end

  describe "归档会话回放（§4.3）" do
    it "按数组原序返回，schema 与 SQLite 路径一致（created_at/role/content）" do
      dir = Path[Dir.tempdir, "sebas-archive-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      archive = dir / "sess-1.json"
      # created_at 故意非递增：证明实现按数组下标而非时间排序
      File.write(archive, <<-JSON)
        [
          {"created_at": "2026-01-02T00:00:00Z", "role": "user", "content": "second"},
          {"created_at": "2026-01-01T00:00:00Z", "role": "assistant", "content": "first"}
        ]
        JSON

      entries = Archive.replay(archive.to_s, dir)
      entries.size.should eq(2)
      first = JSON.parse(entries[0].as_s)
      first["content"].as_s.should eq("second")
      first["created_at"].as_s.should eq("2026-01-02T00:00:00Z")
      first["role"].as_s.should eq("user")
      JSON.parse(entries[1].as_s)["content"].as_s.should eq("first")
      # 只暴露三项固定字段，不夹带其它键
      first.as_h.keys.sort!.should eq(["content", "created_at", "role"])
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    it "带 source 的条目原样透传（迁移 v20 后归档的会话）；无 source 的条目仍只三项" do
      dir = Path[Dir.tempdir, "sebas-archive-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      archive = dir / "sess-src.json"
      File.write(archive, <<-JSON)
        [
          {"created_at": "2026-12-19T00:00:00Z", "role": "user", "content": "from lark",
           "source": {"channel": "lark", "account": "work", "peer": "ou_1", "conversation_type": "group", "sender_id": "ou_9"}},
          {"created_at": "2026-12-19T00:00:01Z", "role": "assistant", "content": "reply"}
        ]
        JSON

      entries = Archive.replay(archive.to_s, dir)
      first = JSON.parse(entries[0].as_s)
      first["source"]["channel"].as_s.should eq("lark")
      first["source"]["conversation_type"].as_s.should eq("group")
      first["source"]["sender_id"].as_s.should eq("ou_9")
      JSON.parse(entries[1].as_s).as_h.keys.sort!.should eq(["content", "created_at", "role"])
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    it "文件缺失 → archive file missing or corrupted" do
      dir = Path[Dir.tempdir, "sebas-archive-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      missing = dir / "nope.json"
      ex = expect_raises(ArchiveUnavailable) { Archive.replay(missing.to_s, dir) }
      ex.message.to_s.should eq("archive file missing or corrupted: #{missing}")
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    it "内容损坏（非 JSON 数组）→ 同样报错，不静默返回空" do
      dir = Path[Dir.tempdir, "sebas-archive-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      broken = dir / "broken.json"
      File.write(broken, %({"not": "an array"}))
      ex = expect_raises(ArchiveUnavailable) { Archive.replay(broken.to_s, dir) }
      ex.message.to_s.should contain("missing or corrupted")
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    it "条目字段非字符串 → 判损坏报错，不静默补空串（#502）" do
      dir = Path[Dir.tempdir, "sebas-archive-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      malformed = dir / "malformed.json"
      File.write(malformed, %([{"role": 1, "content": null}]))
      ex = expect_raises(ArchiveUnavailable) { Archive.replay(malformed.to_s, dir) }
      ex.message.to_s.should contain("missing or corrupted")
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    it "条目缺 created_at → 同样判损坏报错（#502）" do
      dir = Path[Dir.tempdir, "sebas-archive-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      incomplete = dir / "incomplete.json"
      File.write(incomplete, %([{"role": "user", "content": "no timestamp"}]))
      expect_raises(ArchiveUnavailable) { Archive.replay(incomplete.to_s, dir) }
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    it "`..` 越界路径被拒（CWE-22）" do
      base = Path[Dir.tempdir, "sebas-archive-spec", Random::Secure.hex(4)]
      outside = Path[Dir.tempdir, "sebas-archive-spec", "#{Random::Secure.hex(4)}.json"]
      FileUtils.mkdir_p(base)
      File.write(outside, %([{"created_at": "x", "role": "user", "content": "leak"}]))
      escaped = Path[base.to_s, "..", File.basename(outside)].to_s
      expect_raises(ArchiveUnavailable) { Archive.replay(escaped, base) }
    ensure
      FileUtils.rm_rf(base) if base
      File.delete(outside) if outside && File.exists?(outside)
    end

    it "绝对路径越界被拒" do
      base = Path[Dir.tempdir, "sebas-archive-spec", Random::Secure.hex(4)]
      outside = Path[Dir.tempdir, "sebas-archive-spec", "#{Random::Secure.hex(4)}.json"]
      FileUtils.mkdir_p(base)
      File.write(outside, %([{"created_at": "x", "role": "user", "content": "leak"}]))
      expect_raises(ArchiveUnavailable) { Archive.replay(outside.to_s, base) }
    ensure
      FileUtils.rm_rf(base) if base
      File.delete(outside) if outside && File.exists?(outside)
    end
  end
end
