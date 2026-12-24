# frozen_string_literal: true

# spec-external-ok: 隔离实例测量，仅在临时目录与临时 SQLite/本地回环 SMTP 运行，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "../support/m11_6_acceptance_support"

module Sebas
  describe "M11.6 compaction token 触发延迟与封口频率观测（#984）" do
    it "确定性桩：低阈值下封口频率与触发压缩对首响延迟的影响（本机样本）" do
      peer = "measure@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      inputs = (0...10).map { |i| "measure turn #{i}" }

      trigger_provider = M116Provider.new
      trigger_provider.compaction_delay = 20.milliseconds
      trigger_config = M116Acc.config("{idle: {min_tokens: 1}, token: {threshold_tokens: 20}}")
      trigger_first_ms = [] of Float64
      trigger_total_ms = [] of Float64
      trigger_compactions = 0
      trigger_sealed = 0
      M116Acc.with_gateway("measure-trigger", trigger_provider, trigger_config) do |env|
        inputs.each_with_index do |content, i|
          started = Time.instant
          M116Acc.send_message(env.gateway, peer, "m-t-#{i}", content)
          finished = Time.instant
          trigger_total_ms << (finished - started).total_milliseconds
          trigger_first_ms << (trigger_provider.stream_started_at.last - started).total_milliseconds
        end
        trigger_compactions = trigger_provider.compaction_requests.size
        trigger_sealed = env.gateway.store.sealed_topic_segments(session, 20).size
      end

      control_provider = M116Provider.new
      control_provider.compaction_delay = 20.milliseconds
      control_config = M116Acc.config("{idle: {min_tokens: 1}, token: {enabled: false}}")
      control_first_ms = [] of Float64
      control_total_ms = [] of Float64
      control_compactions = 0
      control_sealed = 0
      M116Acc.with_gateway("measure-control", control_provider, control_config) do |env|
        inputs.each_with_index do |content, i|
          started = Time.instant
          M116Acc.send_message(env.gateway, peer, "m-c-#{i}", content)
          finished = Time.instant
          control_total_ms << (finished - started).total_milliseconds
          control_first_ms << (control_provider.stream_started_at.last - started).total_milliseconds
        end
        control_compactions = control_provider.compaction_requests.size
        control_sealed = env.gateway.store.sealed_topic_segments(session, 20).size
      end

      trigger_compactions.should eq(9)
      trigger_sealed.should eq(9)
      control_compactions.should eq(0)
      control_sealed.should eq(0)

      triggered_first = trigger_first_ms[1..]
      control_first = control_first_ms[1..]
      avg = ->(values : Array(Float64)) { values.sum / values.size }
      delta_first = avg.call(triggered_first) - avg.call(control_first)
      delta_total = avg.call(trigger_total_ms[1..]) - avg.call(control_total_ms[1..])
      delta_first.should be >= 5.0
      delta_first.should be <= 500.0
      delta_total.should be >= 5.0
      triggered_first.max.should be <= 500.0
    end
  end
end
