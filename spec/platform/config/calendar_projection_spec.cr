require "spec"
require "../../../src/platform/config/loader"

# 日历写目标配置（M7 #645）：启用即要求目标完整；未启用时整段留空必须无害。
private def calendar_projection_yaml(extra : String) : String
  [
    "agents:",
    "  main: { model: fake/chat }",
    extra,
  ].join("\n")
end

private def projection_targets_yaml(target : String) : String
  [
    "calendar:",
    "  projection:",
    "    enabled: true",
    "    targets:",
    "      - #{target}",
  ].join("\n")
end

describe "日历写目标配置（M7 #645）" do
  it "解析合法目标并暴露三元组所需字段" do
    config = ::Sebas::Platform::Config::Loader.from_content(
      calendar_projection_yaml(projection_targets_yaml(
        "{ account: icloud, base_url: https://caldav.icloud.com, collection: /123/calendars/work/, username: me@example.com }")))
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
    config = ::Sebas::Platform::Config::Loader.from_content(
      calendar_projection_yaml(projection_targets_yaml(
        "{ account: icloud, base_url: https://caldav.icloud.com, collection: /123/calendars/work/, credential: app_password }")))
    config.calendar.projection.targets.first.credential_name.should eq("app_password")
  end

  it "启用但未声明目标被拒" do
    error = expect_raises(::Sebas::Platform::Config::ValidationError) do
      ::Sebas::Platform::Config::Loader.from_content(
        calendar_projection_yaml("calendar:\n  projection:\n    enabled: true\n"))
    end
    error.errors.join("\n").should contain("没有声明 targets")
  end

  it "非 caldav provider 被拒" do
    error = expect_raises(::Sebas::Platform::Config::ValidationError) do
      ::Sebas::Platform::Config::Loader.from_content(
        calendar_projection_yaml(projection_targets_yaml(
          "{ account: gcal, provider: google, base_url: https://example.com, collection: /c/ }")))
    end
    error.errors.join("\n").should contain("只支持 caldav")
  end

  it "非 https base_url 被拒" do
    error = expect_raises(::Sebas::Platform::Config::ValidationError) do
      ::Sebas::Platform::Config::Loader.from_content(
        calendar_projection_yaml(projection_targets_yaml(
          "{ account: icloud, base_url: http://caldav.icloud.com, collection: /c/ }")))
    end
    error.errors.join("\n").should contain("必须是 https://")
  end

  it "集合路径必须以斜杠开头" do
    error = expect_raises(::Sebas::Platform::Config::ValidationError) do
      ::Sebas::Platform::Config::Loader.from_content(
        calendar_projection_yaml(projection_targets_yaml(
          "{ account: icloud, base_url: https://caldav.icloud.com, collection: 123/calendars/work/ }")))
    end
    error.errors.join("\n").should contain("必须以 / 开头")
  end

  it "未启用时不校验目标（默认配置不启用写端口）" do
    config = ::Sebas::Platform::Config::Loader.from_content(
      calendar_projection_yaml("calendar:\n  projection:\n    targets:\n      - { account: x, provider: google, base_url: nope, collection: nope }\n"))
    config.calendar.projection.enabled?.should be_false
  end
end
