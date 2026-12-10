# spec-external-ok: 断言配置加载与校验，base_url 只是被解析的字符串
require "spec"
require "../../../src/platform/config/loader"

# 日历写目标配置（M7 #645）：启用即要求目标完整；未启用时整段留空必须无害。
#
# 注意：targets 一律用**块状** YAML 写法。flow mapping 里 `base_url: https://…` 的
# `:` 在 macOS 的 libyaml 会被判 plain scalar 内冒号（CI 实测 `invalid YAML: found
# unexpected ':'`），块状写法两个平台一致。
private def calendar_projection_yaml(targets : Array(String) = [] of String) : String
  lines = ["agents:", "  main: { model: fake/chat }", "calendar:", "  projection:", "    enabled: true"]
  unless targets.empty?
    lines << "    targets:"
    targets.each { |line| lines << line }
  end
  lines.join("\n")
end

private def projection_target(lines : Array(String)) : String
  (["      - account: icloud"] + lines.map { |line| "        #{line}" }).join("\n")
end

describe "日历写目标配置（M7 #645）" do
  it "解析合法目标并暴露三元组所需字段" do
    config = ::Sebas::Platform::Config::Loader.from_content(calendar_projection_yaml([
      projection_target(["base_url: https://caldav.icloud.com", "collection: /123/calendars/work/", "username: me@example.com"]),
    ]))
    projection = config.calendar.projection
    projection.enabled?.should be_true
    projection.targets.size.should eq(1)
    target = projection.targets.first
    target.provider.should eq("caldav")
    target.account.should eq("icloud")
    target.collection_id.should eq("/123/calendars/work/")
    target.credential_name.should eq("password")
  end

  it "凭据指针可显式覆盖 vault 键名" do
    config = ::Sebas::Platform::Config::Loader.from_content(calendar_projection_yaml([
      projection_target(["base_url: https://caldav.icloud.com", "collection: /123/calendars/work/", "credential: app_password"]),
    ]))
    config.calendar.projection.targets.first.credential_name.should eq("app_password")
  end

  it "启用但未声明目标被拒" do
    error = expect_raises(::Sebas::Platform::Config::ValidationError) do
      ::Sebas::Platform::Config::Loader.from_content(calendar_projection_yaml)
    end
    error.errors.join("\n").should contain("没有声明 targets")
  end

  it "非 caldav provider 被拒" do
    error = expect_raises(::Sebas::Platform::Config::ValidationError) do
      ::Sebas::Platform::Config::Loader.from_content(calendar_projection_yaml([
        projection_target(["provider: google", "base_url: https://example.com", "collection: /c/"]),
      ]))
    end
    error.errors.join("\n").should contain("只支持 caldav")
  end

  it "非 https base_url 被拒" do
    error = expect_raises(::Sebas::Platform::Config::ValidationError) do
      ::Sebas::Platform::Config::Loader.from_content(calendar_projection_yaml([
        projection_target(["base_url: http://caldav.icloud.com", "collection: /c/"]),
      ]))
    end
    error.errors.join("\n").should contain("必须是 https://")
  end

  it "集合路径必须以斜杠开头" do
    error = expect_raises(::Sebas::Platform::Config::ValidationError) do
      ::Sebas::Platform::Config::Loader.from_content(calendar_projection_yaml([
        projection_target(["base_url: https://caldav.icloud.com", "collection: 123/calendars/work/"]),
      ]))
    end
    error.errors.join("\n").should contain("必须以 / 开头")
  end

  it "未启用时不校验目标（默认配置不启用写端口）" do
    yaml = [
      "agents:",
      "  main: { model: fake/chat }",
      "calendar:",
      "  projection:",
      "    targets:",
      "      - account: x",
      "        provider: google",
      "        base_url: nope",
      "        collection: nope",
    ].join("\n")
    config = ::Sebas::Platform::Config::Loader.from_content(yaml)
    config.calendar.projection.enabled?.should be_false
  end
end
