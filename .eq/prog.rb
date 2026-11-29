# == SEBAS PLUGIN PRELUDE (host-injected; do not edit) ==
# 沙箱插件 DSL（design.md §12.2）：声明式注册 + capability 同步 host-call。
$sebas_actions = {}
$sebas_hooks = {}
$sebas_call_seq = 0

class SebasPluginError < RuntimeError
  attr_reader :sebas_code

  def initialize(code, message)
    @sebas_code = code.to_s
    super(message.to_s)
  end
end

def sebas_emit_frame(obj)
  sebas_print(JSON.generate(obj))
  sebas_print("\n")
  nil
end

def sebas_register(table, name, blk)
  unless name.is_a?(String) && !name.empty?
    raise SebasPluginError.new("invalid_registration", "handler name must be a non-empty string")
  end
  if $sebas_actions[name] || $sebas_hooks[name]
    raise SebasPluginError.new("duplicate_registration", "handler already registered: " + name)
  end
  table[name] = blk
  nil
end

def on_action(name, &blk)
  sebas_register($sebas_actions, name, blk)
end

def on_hook(name, &blk)
  sebas_register($sebas_hooks, name, blk)
end

# gate/transform 的 deny 短路（M3-WP5，#17；§12.11 示例 DSL）：
# 抛结构化错误（code=hook_deny，message 为 "deny_code: reason"），
# 宿主按 deny 裁决处理——gate 停链，transform fail-closed。
def deny!(code, reason)
  raise SebasPluginError.new("hook_deny", code.to_s + ": " + reason.to_s)
end

# transform 的修改语法糖（§12.11 示例 DSL）：返回替换后的完整
# payload——宿主按裸返回值语义重过 payload schema 校验。
def modify!(value)
  value
end

def capability(name, params)
  $sebas_call_seq += 1
  call_id = $sebas_call_seq.to_s
  sebas_emit_frame({"type" => "capability_call", "call_id" => call_id,
                    "capability" => name, "params" => params})
  line = sebas_read
  unless line
    raise SebasPluginError.new("capability_channel_closed",
      "no reply for capability call " + call_id)
  end
  reply = JSON.parse(line)
  rtype = reply["type"]
  unless rtype == "capability_result"
    raise SebasPluginError.new("capability_reply_invalid",
      "expected capability_result, got " + rtype.to_s)
  end
  unless reply["call_id"] == call_id
    raise SebasPluginError.new("capability_reply_mismatch",
      "capability reply call_id mismatch (expected " + call_id + ")")
  end
  if reply["ok"] == true
    reply["result"]
  else
    err = reply["error"] || {}
    raise SebasPluginError.new(err["code"] || "capability_failed",
      err["message"] || "capability call failed")
  end
end
# == SEBAS REQUEST BOOTSTRAP (host-injected) ==
$sebas_request_line = sebas_read
$sebas_request_id = ""
begin
  if $sebas_request_line.nil?
    sebas_emit_frame({"type" => "result", "request_id" => "",
                      "ok" => false,
                      "error" => {"code" => "no_request",
                                  "message" => "no request on stdin"}})
    exit 0
  end
  request = JSON.parse($sebas_request_line)
  unless request["protocol_version"] == 1
    sebas_emit_frame({"type" => "result", "request_id" => request["request_id"].to_s,
                      "ok" => false,
                      "error" => {"code" => "unsupported_protocol",
                                  "message" => "protocol_version must be 1"}})
    exit 0
  end
rescue => e
  sebas_emit_frame({"type" => "result", "request_id" => "",
                    "ok" => false,
                    "error" => {"code" => "invalid_request",
                                "message" => e.message.to_s}})
  exit 0
end
$sebas_request_id = request["request_id"].to_s
$action = request["action"]
$context = request["context"] || {}
$payload = request["payload"] || {}
$config = request["config"] || {}
$idempotency_key = request["idempotency_key"]
# == SEBAS PLUGIN LOAD (host-injected) ==
begin# == plugin source (begin) ==
on_action "run" do |payload|
  payload["x"]
end
# == plugin source (end) ==
rescue SebasPluginError => e
  sebas_emit_frame({"type" => "result", "request_id" => $sebas_request_id,
                    "ok" => false,
                    "error" => {"code" => e.sebas_code, "message" => e.message.to_s}})
  exit 0
rescue => e
  sebas_emit_frame({"type" => "result", "request_id" => $sebas_request_id,
                    "ok" => false,
                    "error" => {"code" => "plugin_exception",
                                "message" => "load failed: " + e.message.to_s}})
  exit 0
end
# == SEBAS DISPATCH (host-injected) ==
sebas_emit_frame({"type" => "registered",
                  "actions" => $sebas_actions.keys,
                  "hooks" => $sebas_hooks.keys})
handler = $sebas_actions[$action] || $sebas_hooks[$action]
if handler.nil?
  sebas_emit_frame({"type" => "result", "request_id" => $sebas_request_id,
                    "ok" => false,
                    "error" => {"code" => "handler_not_registered",
                                "message" => "no handler registered for " + $action.to_s}})
else
  begin
    value = handler.call($payload)
    json_like = value.is_a?(Hash) || value.is_a?(Array) || value.is_a?(String) ||
                value.is_a?(Integer) || value.is_a?(Float) ||
                value == true || value == false || value.nil?
    if json_like
      sebas_emit_frame({"type" => "result", "request_id" => $sebas_request_id,
                        "ok" => true, "value" => value})
    else
      sebas_emit_frame({"type" => "result", "request_id" => $sebas_request_id,
                        "ok" => false,
                        "error" => {"code" => "invalid_result",
                                    "message" => "handler must return a JSON-like value"}})
    end
  rescue SebasPluginError => e
    sebas_emit_frame({"type" => "result", "request_id" => $sebas_request_id,
                      "ok" => false,
                      "error" => {"code" => e.sebas_code, "message" => e.message.to_s}})
  rescue => e
    sebas_emit_frame({"type" => "result", "request_id" => $sebas_request_id,
                      "ok" => false,
                      "error" => {"code" => "plugin_exception",
                                  "message" => e.message.to_s}})
  end
end
exit 0