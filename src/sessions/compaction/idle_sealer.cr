# frozen_string_literal: true

require "atomic"
require "./compactor"
require "./settings"
require "../lifecycle/lifecycle"
require "../../platform/config/reload"
require "../../platform/store/store"

# 闲置封口后台作业（M4x-TopicSeg-WP2 #540，契约 §2.2/§7.1/§10）。
#
# 独立 supervisor 子树（契约 §9：不挂 scheduling——后者是每会话派发器，非
# 周期作业）：自带 start/stop 与周期扫描，装配由 gateway 完成（run 启动、
# shutdown 停止）。每轮扫描：
# 1. 取 `Config::CURRENT` 快照解析 per-agent 配置（热更新：新扫描周期即生效）；
# 2. 遍历非 archived、非 fork_child 会话的 open 段；
# 3. open 段闲置 ≥ `idle_after` 且段内原文 token 估计 ≥ `min_tokens` → 调压缩器
#    生成摘要、按 `last_transcript_id` 锚点原子封口（锚点后才到的消息由段机制
#    紧接开下一段，§10）；
# 4. 单会话失败仅记日志、段保持 open（§10 失败不阻塞 turn）。
#
# 压缩器：由装配方注入（`property compactor`）。#424 起 gateway 注入
# `LLMCompactor`（LLM 摘要，走该 agent 绑定 Provider）；`CompactionTailCompactor`
# 仅作离线/降级口径与确定性桩，不再是生产路径。
module Sebas
  module Sessions
    module Compaction
      class IdleSealer
        Log           = ::Sebas::Log.for("sessions.compaction.idle")
        SCAN_INTERVAL = 30.seconds

        # reload 再装配时可由 wire_compaction 替换（作业实例保留运行状态，
        # 见 #554 核验 m2：重建实例会既未 start 也漏 stop）
        property runner : CompactionRunner
        property compactor : SessionCompactor

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @lifecycle : Lifecycle::Store,
                       @runner : CompactionRunner,
                       @compactor : SessionCompactor,
                       @scan_interval : ::Time::Span = SCAN_INTERVAL,
                       @clock : Proc(::Time) = -> { ::Time.utc },
                       @config_provider : Proc(::Sebas::Platform::Config::Config) = -> { ::Sebas::Platform::Config::CURRENT.get })
          @running = Atomic(Bool).new(false)
          @generation = Atomic(Int32).new(0)
        end

        def running? : Bool
          @running.get
        end

        def start : Nil
          return if @running.swap(true)
          generation = @generation.add(1) + 1
          Log.info { "idle sealing supervisor started (interval=#{@scan_interval})" }
          spawn do
            # generation 守卫：stop 后立即 start 时，旧 fiber 醒来发现代号已换即退出
            while @running.get && @generation.get == generation
              begin
                scan_once
              rescue ex : ::Exception
                Log.error(exception: ex) { "idle sealing scan crashed; next tick retries" }
              end
              sleep @scan_interval
            end
          end
        end

        def stop : Nil
          @running.set(false)
        end

        # 单轮扫描（可测试）：返回本轮成功封口数。
        def scan_once : Int32
          config = @config_provider.call
          now = @clock.call
          sealed = 0
          @lifecycle.list.each do |row|
            next if row.status == "archived"
            next if row.kind == ::Sebas::Platform::Store::TOPIC_SEGMENT_SKIP_KIND
            settings = Settings.resolve(config, row.agent_id)
            next unless settings.enabled
            open = @store.open_topic_segment(row.session_key)
            next if open.nil?
            last_active = parse_time(row.last_active_at)
            if last_active.nil?
              Log.warn { "idle scan skipped: unparsable last_active_at (session=#{row.session_key})" }
              next
            end
            next if now - last_active < settings.idle_after
            transcript = @store.transcripts(row.session_key, open.first_transcript_id - 1)
            next if IdleSealer.estimate_tokens(transcript.map(&.content)) < settings.min_tokens
            begin
              sealed += 1 if seal(session_key: row.session_key, open: open, transcript: transcript)
            rescue ex : ::Exception
              Log.warn(exception: ex) { "idle seal skipped (session=#{row.session_key}); segment kept open" }
            end
          end
          sealed
        end

        # token 启发式（契约 §7.1：首版启发式起点，实测后校准）：
        # CJK 字符按 1 token，其余字符按 4 字符 ≈ 1 token 估算。
        def self.estimate_tokens(texts : Array(String)) : Int32
          texts.sum do |text|
            cjk = 0
            other = 0
            text.each_char do |char|
              if char.ord >= 0x2E80
                cjk += 1
              else
                other += 1
              end
            end
            cjk + (other + 3) // 4
          end
        end

        private def seal(session_key : String,
                         open : ::Sebas::Platform::Store::TopicSegment,
                         transcript : Array(::Sebas::Platform::Store::TranscriptRow)) : Bool
          # 锚点 = 纳入摘要的最后一条 id（无行则段首前一位）：快照读完后、
          # 封口前到达的新消息 id > 锚点，由 store 紧接开下一段承接——
          # 不得用当前转写尾作锚点（否则未进摘要的消息会被封进已封段，#554 核验 m1）
          anchor = transcript.last?.try(&.id) || (open.first_transcript_id - 1)
          committed = false
          @runner.run(@compactor, session_key, transcript.map(&.content)) do |result|
            # 提交方=调用方（CompactionRunner 契约）：摘要只落段行；按锚点原子封口。
            outcome = @lifecycle.seal_segment(session_key, anchor,
              ::Sebas::Platform::Store::TopicSegmentSummary.new(result.summary, result.summary_tokens))
            committed = !outcome.nil?
          end
          committed
        end

        private def parse_time(raw : String) : ::Time?
          ::Time.parse_rfc3339(raw)
        rescue ::Time::Format::Error
          nil
        end
      end
    end
  end
end
