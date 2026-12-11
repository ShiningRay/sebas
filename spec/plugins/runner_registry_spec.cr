require "spec"
require "../support/plugins_spec_helper"

# 插件 runner 统一登记表接线（M8.5-WP3 #589）：每次 action/hook 起解释器子
# 进程登记、终态在 ensure 注销；四条退出路径（正常/超时/协议违规/崩溃）都要
# 配对；owner 恒 null（Runner#call 无 session 身份）；bytes_out 只计数不留内容。
module Sebas
  describe "plugin runner 进程登记（M8.5-WP3 #589）" do
    interp = PluginSpecSupport.interpreter
    if interp
      it "正常返回：source/owner/command 可见，终态配对且 bytes_out 计数" do
        processes = Platform::ProcessRegistry.new
        started = [] of Hash(String, JSON::Any)
        exited = [] of Hash(String, JSON::Any)
        processes.on_event = ->(kind : String, payload : Hash(String, JSON::Any)) do
          started << payload if kind == "process.started"
          exited << payload if kind == "process.exited"
        end
        dispatch = PluginSpecSupport.make_dispatch(interp.as(Array(String)), processes)
        outcome = dispatch.call_action("echo", "ping", JSON.parse("{}"),
          JSON.parse(%({"msg":"hi"})))
        outcome.ok.should be_true

        processes.size.should eq(0) # 严格配对：终态即注销
        started.size.should eq(1)
        started.first["source"].as_s.should eq("plugin:echo")
        started.first["owner"].raw.should be_nil
        started.first["command"].as_s.should contain("sebas-plugin-")
        exited.size.should eq(1)
        exited.first["reason"].as_s.should eq("exited")
        exited.first["exit_code"].as_i.should eq(0)
        # 应答帧（含 registered/capability/result 之外的 result）确实有字节产生。
        exited.first["bytes_out"].as_i.should be > 0
        processes.finished_list.first.bytes_out.should be > 0
      end

      it "超时路径：终态 reason=timeout 且注销配对" do
        processes = Platform::ProcessRegistry.new
        exited = [] of Hash(String, JSON::Any)
        processes.on_event = ->(kind : String, payload : Hash(String, JSON::Any)) do
          exited << payload if kind == "process.exited"
        end
        dispatch = PluginSpecSupport.make_dispatch(interp.as(Array(String)), processes)
        outcome = dispatch.call_action("spin", "spin", JSON.parse("{}"), JSON.parse("{}"))
        outcome.error_code.should eq("timeout")
        processes.size.should eq(0)
        exited.size.should eq(1)
        exited.first["reason"].as_s.should eq("timeout")
      end

      it "崩溃路径：终态 reason=crashed 且注销配对" do
        processes = Platform::ProcessRegistry.new
        exited = [] of Hash(String, JSON::Any)
        processes.on_event = ->(kind : String, payload : Hash(String, JSON::Any)) do
          exited << payload if kind == "process.exited"
        end
        dispatch = PluginSpecSupport.make_dispatch(interp.as(Array(String)), processes)
        outcome = dispatch.call_action("crash", "boom", JSON.parse("{}"), JSON.parse("{}"))
        outcome.error_code.should eq("plugin_crash")
        processes.size.should eq(0)
        exited.size.should eq(1)
        exited.first["reason"].as_s.should eq("crashed")
      end

      it "协议违规路径：终态 reason=terminated 且注销配对" do
        processes = Platform::ProcessRegistry.new
        exited = [] of Hash(String, JSON::Any)
        processes.on_event = ->(kind : String, payload : Hash(String, JSON::Any)) do
          exited << payload if kind == "process.exited"
        end
        dispatch = PluginSpecSupport.make_dispatch(interp.as(Array(String)), processes)
        outcome = dispatch.call_action("undeclared-reg", "ping", JSON.parse("{}"),
          JSON.parse("{}"))
        outcome.error_code.should eq("undeclared_registration")
        processes.size.should eq(0)
        exited.size.should eq(1)
        exited.first["reason"].as_s.should eq("terminated")
      end

      it "并发调用：各自独立登记，全部终态后表清空" do
        processes = Platform::ProcessRegistry.new
        started = [] of Hash(String, JSON::Any)
        exited = [] of Hash(String, JSON::Any)
        processes.on_event = ->(kind : String, payload : Hash(String, JSON::Any)) do
          started << payload if kind == "process.started"
          exited << payload if kind == "process.exited"
        end
        dispatch = PluginSpecSupport.make_dispatch(interp.as(Array(String)), processes)
        done = Channel(Bool).new
        2.times do
          spawn do
            outcome = dispatch.call_action("echo", "ping", JSON.parse("{}"),
              JSON.parse(%({"msg":"concurrent"})))
            done.send(outcome.ok)
          end
        end
        results = Array(Bool).new
        2.times { results << done.receive }
        results.should eq([true, true])
        processes.size.should eq(0)
        started.size.should eq(2)
        ids = started.map(&.["id"].as_s)
        ids.uniq.size.should eq(2)
        exited.size.should eq(2)
        reasons = exited.map(&.["reason"].as_s)
        reasons.should eq(["exited", "exited"])
      end
    end
  end
end
