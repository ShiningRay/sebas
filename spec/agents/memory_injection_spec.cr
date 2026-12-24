# spec-external-ok: 仅在临时目录读写本地记忆文件，不访问任何外部服务
require "spec"
require "file_utils"
require "random/secure"
require "../../src/agents/memory/memory"
require "../../src/sessions/compaction/token_estimate"

def memory_injection_spec_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-memory-injection-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  dir
end

module Sebas
  describe "三层记忆启动注入（M11.3-WP2 #957，契约 agent-memory-layers.md §4.2 / §6）" do
    it "E2 纯函数组装：SOUL → MEMORY → USER 依次出现，各层带固定小标题定界" do
      text = ::Sebas::Agents::Memory::Injection.assemble(
        "soul 正文", "memory 正文", "user 正文", 4000, 2000, 1000)
      text.should eq(
        "## SOUL\n\nsoul 正文\n\n## MEMORY\n\nmemory 正文\n\n## USER\n\nuser 正文")
      soul = text.index!("## SOUL")
      memory = text.index!("## MEMORY")
      user = text.index!("## USER")
      soul.should be < memory
      memory.should be < user
    end

    it "E3 缺失层：空串或空白层整层不出现，全部缺失返回空串" do
      injection = ::Sebas::Agents::Memory::Injection
      only_soul = injection.assemble("只有人格", "", "  \n\t", 4000, 2000, 1000)
      only_soul.should eq("## SOUL\n\n只有人格")
      only_soul.should_not contain("## MEMORY")
      only_soul.should_not contain("## USER")

      only_memory = injection.assemble("", "只有记忆", "", 4000, 2000, 1000)
      only_memory.should eq("## MEMORY\n\n只有记忆")

      injection.assemble("", "", "", 4000, 2000, 1000).should eq("")
    end

    it "E4 预算：超限保留头部、尾部标注省略估算 token 数；预算 0 不设限" do
      injection = ::Sebas::Agents::Memory::Injection
      # 26 个 ASCII 字符估算 7 token；预算 5 保留前 20 字符（5 token），省略 2 token。
      ascii = "abcdefghijklmnopqrstuvwxyz"
      truncated = injection.assemble(ascii, "", "", 5, 2000, 1000)
      truncated.should eq(
        "## SOUL\n\nabcdefghijklmnopqrst\n[truncated: 2 estimated tokens omitted]")
      head = "abcdefghijklmnopqrst"
      ::Sebas::Sessions::Compaction::TokenEstimate.estimate(head).should be <= 5
      ::Sebas::Sessions::Compaction::TokenEstimate.estimate(ascii).should eq(7)
      truncated.should_not contain("uvwxyz")

      # CJK 每字 1 token：10 字预算 3 → 保留前 3 字，省略 7 token。
      cjk = "一二三四五六七八九十"
      cjk_truncated = injection.assemble("", cjk, "", 0, 3, 0)
      cjk_truncated.should eq(
        "## MEMORY\n\n一二三\n[truncated: 7 estimated tokens omitted]")

      # 预算 0 = 不设限（各层独立）：超长正文完整保留、无截断标注。
      unlimited = injection.assemble(ascii, cjk, ascii, 0, 0, 0)
      unlimited.should contain("## SOUL\n\n#{ascii}")
      unlimited.should contain("## MEMORY\n\n#{cjk}")
      unlimited.should contain("## USER\n\n#{ascii}")
      unlimited.should_not contain("[truncated:")

      # 独立预算：仅 SOUL 截断，MEMORY 不截断。
      mixed = injection.assemble(ascii, ascii, ascii, 2, 0, 1000)
      mixed.should contain("## SOUL\n\nabcdefgh\n[truncated: 5 estimated tokens omitted]")
      mixed.should contain("## MEMORY\n\n#{ascii}")
      mixed.should contain("## USER\n\n#{ascii}")
      mixed.scan("[truncated:").size.should eq(1)
    end

    it "估算口径与 IdleSealer#estimate_tokens 一致（委托 TokenEstimate）" do
      estimate = ::Sebas::Sessions::Compaction::TokenEstimate
      estimate.estimate("abcd").should eq(1)
      estimate.estimate("abcde").should eq(2)
      estimate.estimate("你好").should eq(2)
      estimate.estimate("你a").should eq(2)

      text = "abc你defg"
      total = estimate.estimate(text)
      # 预算取 total - 1 必然截断，且省略数按同一口径计算。
      truncated = ::Sebas::Agents::Memory::Injection.assemble("", "", text, 0, 0, total.to_i32 - 1)
      truncated.should contain("[truncated:")
      truncated.should contain("estimated tokens omitted]")
    end

    it "E6 每 turn 读一次文件：手改后下一次调用读到新内容，缺失层不建文件" do
      dir = memory_injection_spec_dir("per-turn-read")
      begin
        injection = ::Sebas::Agents::Memory::Injection
        settings = ::Sebas::Agents::Memory::Settings::InjectSettings.new(true, 4000, 2000, 1000)
        missing = dir / "not-created"
        injection.for_agent(missing, settings).should eq("")
        Dir.exists?(missing).should be_false

        store = ::Sebas::Agents::Memory::Store.new(dir)
        store.write_soul("soul-v1")
        store.write_memory("memory-v1")
        first = injection.for_agent(dir, settings)
        first.should contain("## SOUL\n\nsoul-v1")
        first.should contain("## MEMORY\n\nmemory-v1")
        first.should_not contain("## USER")

        store.write_memory("memory-v2")
        second = injection.for_agent(dir, settings)
        second.should contain("## MEMORY\n\nmemory-v2")
        second.should_not contain("memory-v1")
        second.should contain("soul-v1")

        # 开关关闭：即使三层都在也返回空串，且不创建缺失目录。
        disabled = ::Sebas::Agents::Memory::Settings::InjectSettings.new(false, 4000, 2000, 1000)
        injection.for_agent(dir, disabled).should eq("")
        injection.for_agent(missing, disabled).should eq("")
        Dir.exists?(missing).should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end
