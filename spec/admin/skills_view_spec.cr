require "spec"
require "file_utils"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/platform/store/store"

# 技能只读视图（M9.3-WP3 #716，契约 capability-admin-view.md §3.3–§3.4）。
#
# 断言落四件事：① `stale` 与 `Curator#stale_candidates` 同口径（无 usage 不算、
# locked/pinned 跳过）；② 读取不写 usage——`skills.view` 前后 sidecar 字节不变；
# ③ usage sidecar 读不出来时 `usage_available=false`，而不是伪装成「都没用过」；
# ④ 两传输同形——`skills.list` 在服务层只存在一份，注入前后经 `Commands#call`。
private def skills_view_root : Path
  dir = Path[Dir.tempdir].join("sebas-skills-view-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(dir)
  dir
end

private def write_skill(root : Path, name : String, description : String = "desc",
                        frontmatter_extra : String = "", body : String = "Body text.") : Nil
  Dir.mkdir_p(root / name)
  File.write(root / name / "SKILL.md",
    "---\nname: #{name}\ndescription: #{description}\n#{frontmatter_extra}---\n\n#{body}\n")
end

private def write_usage_sidecar(root : Path, entries : Hash(String, Time)) : Nil
  skills = entries.each_with_object({} of String => JSON::Any) do |(name, at), acc|
    acc[name] = JSON::Any.new({
      "use_count"        => JSON::Any.new(3_i64),
      "view_count"       => JSON::Any.new(1_i64),
      "patch_count"      => JSON::Any.new(2_i64),
      "last_activity_at" => JSON::Any.new(at.to_rfc3339),
    } of String => JSON::Any)
  end
  File.write(root / ".usage.json", {"skills" => JSON::Any.new(skills)}.to_json)
end

private def skills_view_json(result : Sebas::Admin::Service::Result) : JSON::Any
  JSON::Any.new(result.payload || raise "expected payload (status #{result.status}: #{result.error})")
end

private def skills_view_entry(payload : JSON::Any, name : String) : JSON::Any
  payload["skills"].as_a.find { |item| item["name"].as_s == name } ||
    raise "missing skill entry '#{name}'"
end

describe "技能只读视图 SkillsView（M9.3-WP3 #716）" do
  it "stale 与 Curator#stale_candidates 同口径：无 usage / locked / pinned 都不算" do
    root = skills_view_root
    write_skill(root, "fresh")
    write_skill(root, "stale")
    write_skill(root, "never-used")
    write_skill(root, "pinned", frontmatter_extra: "pin: true\n")
    write_skill(root, "locked", frontmatter_extra: "lock: true\n")
    old = Time.utc - 200.days
    write_usage_sidecar(root, {
      "fresh"  => Time.utc - 1.hour,
      "stale"  => old,
      "pinned" => old,
      "locked" => old,
    } of String => Time)

    result = Sebas::Admin::Service::SkillsView.new(root).list({} of String => JSON::Any)
    result.status.should eq(200)
    payload = skills_view_json(result)

    payload["usage_available"].as_bool.should be_true
    skills_view_entry(payload, "stale")["stale"].as_bool.should be_true
    skills_view_entry(payload, "fresh")["stale"].as_bool.should be_false
    skills_view_entry(payload, "never-used")["stale"].as_bool.should be_false
    skills_view_entry(payload, "pinned")["stale"].as_bool.should be_false
    skills_view_entry(payload, "locked")["stale"].as_bool.should be_false

    # 与决策器本身逐条一致，防两处口径漂移
    stale = Sebas::Agents::Skills::Curator.new(root).stale_candidates
    payload["skills"].as_a.each do |item|
      name = item["name"].as_s
      item["stale"].as_bool.should eq(stale.includes?(name))
    end
  end

  it "usage 计数为三类动作之和，无记录给 0 与 null" do
    root = skills_view_root
    write_skill(root, "counted")
    write_skill(root, "untouched")
    write_usage_sidecar(root, {"counted" => Time.utc - 1.day} of String => Time)

    payload = skills_view_json(
      Sebas::Admin::Service::SkillsView.new(root).list({} of String => JSON::Any))
    counted = skills_view_entry(payload, "counted")
    counted["usage"]["count"].as_i64.should eq(6_i64)
    counted["usage"]["last_activity"].as_s?.should_not be_nil
    untouched = skills_view_entry(payload, "untouched")
    untouched["usage"]["count"].as_i64.should eq(0_i64)
    untouched["usage"]["last_activity"].raw.should be_nil
  end

  it "usage sidecar 读不出来时 usage_available=false，stale 全部 false" do
    root = skills_view_root
    write_skill(root, "any-skill")
    File.write(root / ".usage.json", "[]")

    payload = skills_view_json(
      Sebas::Admin::Service::SkillsView.new(root).list({} of String => JSON::Any))
    payload["usage_available"].as_bool.should be_false
    skills_view_entry(payload, "any-skill")["stale"].as_bool.should be_false
  end

  it "skills.view 返回正文与前缀，且不写 usage（sidecar 字节不变）" do
    root = skills_view_root
    write_skill(root, "reader", description: "reads things", body: "Read this body.")
    write_usage_sidecar(root, {"reader" => Time.utc - 1.hour} of String => Time)
    sidecar = root / ".usage.json"
    before = File.read(sidecar)

    result = Sebas::Admin::Service::SkillsView.new(root).view(
      {"name" => JSON::Any.new("reader")})
    result.status.should eq(200)
    payload = skills_view_json(result)
    payload["body"].as_s.should eq("Read this body.")
    payload["front_matter"]["description"].as_s.should eq("reads things")
    payload["locked"].as_bool.should be_false

    File.read(sidecar).should eq(before)
  end

  it "缺失 / 空 / 非法名称给 400，未知技能给 404 not_found" do
    root = skills_view_root
    write_skill(root, "exists")
    view = Sebas::Admin::Service::SkillsView.new(root)

    view.view({} of String => JSON::Any).status.should eq(400)
    view.view({"name" => JSON::Any.new("")}).status.should eq(400)
    missing = view.view({"name" => JSON::Any.new("nope")})
    missing.status.should eq(404)
    missing.error.to_s.should contain("not_found")
  end

  it "Commands 未注入时 501，注入后与直调同形（IPC/HTTP 共用一份语义）" do
    root = skills_view_root
    write_skill(root, "wired")
    store = Sebas::Platform::Store::Store.new(root / "sebas.db")
    commands = Sebas::Admin::Service::Commands.new(store, root)

    (commands.call("skills.list", {} of String => JSON::Any) || raise "skills.list missing").status.should eq(501)

    view = Sebas::Admin::Service::SkillsView.new(root)
    commands.skills_view = view
    via_command = commands.call("skills.list", {} of String => JSON::Any) || raise "skills.list missing"
    via_view = view.list({} of String => JSON::Any)
    via_command.status.should eq(via_view.status)
    via_command.payload.should eq(via_view.payload)
  end
end
