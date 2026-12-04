require "json"
require "spec"

# M6.8-WP3（#530）：回放命中对账。
#
# 「每个回放步骤都被命中」不能靠文本扫描证明——名字被人写下，不等于那条路径被执行。
# 这里用 `FIXTURE_HITS`（只有 handler 真读到载荷时才会写入）在**整套 spec 收尾时**
# 与各目录 `_manifest.json` 对账：清单里每个载荷要么被回放过，要么在 `_meta.json`
# 的 `never_served` 里被显式登记。
#
# 为什么放在 `Spec.after_suite`：命中统计跨越多个 spec 文件，逐用例断言看不到别人
# 的命中。
#
# 过滤运行（`crystal spec -e "…"`）只会跑一部分用例，没跑到的回放路径当然不会命中，
# 那不是死载荷。这种情况用 `SEBAS_FIXTURE_HITS=advisory` 降级为提示；默认严格。
module FixtureHits
  MANIFEST_NAME = "_manifest.json"

  # 清单里的载荷（相对 provider 目录的文件名）。
  def self.listed(dir : ::Path) : Array(String)
    ::JSON.parse(::File.read(dir / MANIFEST_NAME, encoding: "UTF-8"))["fixtures"].as_a.map(&.as_s)
  end

  # `_meta.json` 里显式登记的「已知不会被测」的载荷（含原因）。
  def self.never_served(dir : ::Path) : Array(String)
    meta_path = dir / "_meta.json"
    return [] of String unless ::File.exists?(meta_path)
    raw = ::JSON.parse(::File.read(meta_path, encoding: "UTF-8"))["never_served"]?
    return [] of String if raw.nil?
    raw.as_a.map(&.as_s)
  end

  # 返回「清单里有、登记表里没有、却一次也没被回放」的载荷（带 provider 前缀）。
  def self.misses(dirs : Hash(String, ::Path), hits : Set(String)) : Array(String)
    misses = [] of String
    dirs.each do |provider, dir|
      excluded = never_served(dir).to_set
      listed(dir).each do |file|
        next if excluded.includes?(file)
        key = "#{provider}/#{::File.basename(file, ".json")}"
        misses << key unless hits.includes?(key)
      end
    end
    misses.sort!
  end

  def self.strict? : Bool
    (ENV["SEBAS_FIXTURE_HITS"]? || "strict") != "advisory"
  end

  def self.register(dirs : Hash(String, ::Path), hits : Set(String)) : Nil
    Spec.after_suite do
      missed = misses(dirs, hits)
      if missed.empty?
        puts "回放命中对账：清单里的载荷全部被回放过（或已在 _meta.json 的 never_served 登记）"
      elsif strict?
        # after_suite 抛异常时，Spec 的 formatter 仍会先打印「N examples, 0 failures」再 Aborted!，
        # 靠文本解析「0 failures」的 CI 会误判为绿；这里先在 STDERR 打一条显式失败标记。
        STDERR.puts "FIXTURE HITS CHECK FAILED: #{missed.size} 份载荷未被回放 -> #{missed.join(", ")}"
        raise ::Spec::AssertionFailed.new(
          "以下 fixture 一次也没被回放（回放空转）：#{missed.join(", ")}。" \
          "要么让它进入真实回放路径，要么在 #{MANIFEST_NAME} 所在目录的 _meta.json 的 never_served 里写明为什么不该被回放。" \
          "如果这次只跑了部分用例（crystal spec -e …），用 SEBAS_FIXTURE_HITS=advisory 降级为提示。",
          __FILE__, __LINE__)
      else
        puts "回放命中对账（advisory）：未命中 #{missed.join(", ")}"
      end
    end
  end
end
