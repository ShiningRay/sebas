# spec-external-ok: 钉钉 setup 渠道表入口断言，全部零网络（M10.3-WP5 #891）。
require "spec"
require "../../../src/platform/setup/channel_accounts"

describe Sebas::Platform::Setup do
  it "dingtalk 在 CHANNEL_KINDS 白名单中" do
    ::Sebas::Platform::Setup::CHANNEL_KINDS.should contain("dingtalk")
  end

  it "dingtalk 在 CHANNEL_LABELS 中" do
    ::Sebas::Platform::Setup::CHANNEL_LABELS["dingtalk"].should contain("钉钉")
  end

  it "dingtalk 在 CHANNEL_CREDENTIALS 中且凭据键正确" do
    ::Sebas::Platform::Setup::CHANNEL_CREDENTIALS["dingtalk"].should contain("client_id")
    ::Sebas::Platform::Setup::CHANNEL_CREDENTIALS["dingtalk"].should contain("client_secret")
  end
end
