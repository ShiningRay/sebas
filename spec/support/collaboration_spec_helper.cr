require "../../src/agents/agents"
require "../../src/channels/registry"
require "../../src/orchestration/collaboration/collaboration"
require "../../src/tools/face"

# 装配层同径构造（#185 WP1；#714 起单点）：直接调 `Tools::Face#build`，
# 不再在本文件复制「默认面 → 协作面 → 白名单裁剪」序列——装配口径只有一份。
# 共用 helper（CodeRabbit）：两个 spec 文件 require 本文件，避免跨文件顶层依赖。
def collab_tool_face(messenger, allowed : Array(String))
  channels = ::Sebas::Channels::Registry.new
  agent = ::Sebas::Platform::Config::AgentConfig.from_yaml(
    "model: test\ntools:\n  allow:\n    - #{allowed.join("\n    - ")}")
  face = ::Sebas::Tools::Face.build(channels, messenger, agent, false,
    config: ::Sebas::Platform::Config::Config.new, fork_registrar: nil)
  {::Sebas::Tools::Executor.new(face.effective, channels), face.effective, channels}
end
