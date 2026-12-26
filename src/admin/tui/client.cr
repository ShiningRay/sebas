require "json"
require "socket"
require "../ipc/protocol"

# TUI 客户端（M0-WP7，自写最小 TUI——termisu 36★ 活跃度存疑 spike 未过预期口径）：
# 读 discovery.json 连入 IPC server，hello 握手，事件订阅 + 命令请求。
# 终端交互层（会话流实时渲染/审批问答）在 app.cr。
module Sebas
  module Admin
    module TUI
      record RequestOutcome, status : Symbol, frame : Hash(String, JSON::Any)?

      class Client
        getter? protocol_ok : Bool

        @token : String?

        # 兼容既有 TUI 调用（位置参数 read_timeout）；新增可选项（M12.5-WP1 #1055）：
        # - token: 显式覆盖 discovery token（SEBAS_TOKEN 等；nil = 用 discovery 内 token）；
        # - discovery_reader: 注入 discovery 读取（测试/隔离；缺省 File.read）；
        # - connect_timeout: TCP 连接超时（缺省沿用旧行为）。
        def initialize(discovery_path : String | Path, @read_timeout : Time::Span = 10.seconds,
                       *, token : String? = nil,
                       discovery_reader : Proc(String, String)? = nil,
                       connect_timeout : Time::Span? = nil)
          raw = discovery_reader ? discovery_reader.call(discovery_path.to_s) : File.read(discovery_path)
          meta = JSON.parse(raw)
          protocol = meta["protocol"].as_s
          version = meta["version"].as_i
          host = meta["host"].as_s
          port = meta["port"].as_i
          transport = meta["transport"]?.try(&.as_s?) || "tcp"
          unless protocol == IPC::PROTOCOL && version == IPC::VERSION
            raise ::Socket::ConnectError.new("discovery protocol mismatch")
          end
          unless transport == "tcp"
            raise ::Socket::ConnectError.new("discovery transport mismatch")
          end
          @token = token.nil? ? meta["token"]?.try(&.as_s?) : token # discovery.json 同源：写命令认证凭据
          @io = if ct = connect_timeout
                  TCPSocket.new(host, port, connect_timeout: ct.total_seconds)
                else
                  TCPSocket.new(host, port)
                end
          @io.sync = true
          @io.write_timeout = @read_timeout
          @io.read_timeout = @read_timeout
          @protocol_ok = false
        end

        # hello 握手；caps 协商；token 随帧上行（写命令认证）
        def handshake(caps : Array(String) = IPC::CAPABILITIES) : Hash(String, JSON::Any)?
          hello = IPC::Hello.new(IPC::PROTOCOL, IPC::VERSION, caps, @token)
          @io.puts(hello.to_frame)
          frame = read_response do |data|
            data["type"]?.try(&.as_s?) == "hello_ack"
          end
          if frame
            ack_protocol = frame["protocol"]?.try(&.as_s?)
            ack_version = frame["version"]?.try(&.as_i?)
            if (ack_protocol && ack_protocol != IPC::PROTOCOL) ||
               (ack_version && ack_version != IPC::VERSION)
              frame = nil
            end
          end
          @protocol_ok = !frame.nil?
          frame
        end

        # 只写帧、不等待响应（响应由调用方的读循环统一分发，避免两个读者抢同一 socket）
        def send_frame(body : Hash(String, JSON::Any)) : Nil
          @io.puts(JSON::Any.new(body).to_json)
        end

        def request(type : String, payload : Hash(String, JSON::Any) = {} of String => JSON::Any,
                    id : String = Random::Secure.hex(6)) : Hash(String, JSON::Any)?
          body = {"type" => JSON::Any.new(type), "id" => JSON::Any.new(id)}
          payload.each { |k, v| body[k] = v }
          @io.puts(JSON::Any.new(body).to_json)
          read_response { |data| data["id"]?.try(&.as_s?) == id }
        end

        # 带明确结果分类的请求（CLI 退出码 6 超时 / 3 断连与坏帧需要区分）。
        # 与 request 共用同一 socket/帧合并语义：payload 中的 id 可覆盖帧关联键
        # （approvals.approve 等既有协议约定），因此以最终 body["id"] 匹配响应。
        def request_outcome(type : String, payload : Hash(String, JSON::Any) = {} of String => JSON::Any,
                            id : String = Random::Secure.hex(6),
                            timeout : Time::Span = @read_timeout) : RequestOutcome
          body = {"type" => JSON::Any.new(type), "id" => JSON::Any.new(id)}
          payload.each { |k, v| body[k] = v }
          issued_id = body["id"].as_s
          @io.write_timeout = timeout
          @io.puts(JSON::Any.new(body).to_json)
          deadline = Time.instant + timeout
          while Time.instant < deadline
            remaining = deadline - Time.instant
            break if remaining <= Time::Span.zero
            @io.read_timeout = remaining
            line = begin
              @io.gets
            rescue IO::TimeoutError
              return RequestOutcome.new(:timeout, nil)
            rescue IO::Error | Socket::Error
              return RequestOutcome.new(:closed, nil)
            end
            return RequestOutcome.new(:closed, nil) if line.nil?
            data = begin
              JSON.parse(line).as_h?
            rescue JSON::ParseException
              return RequestOutcome.new(:protocol, nil)
            end
            return RequestOutcome.new(:protocol, nil) unless data
            if data["id"]?.try(&.as_s?) == issued_id
              return RequestOutcome.new(:ok, data)
            end
          end
          RequestOutcome.new(:timeout, nil)
        ensure
          @io.read_timeout = @read_timeout if @io
        end

        # 读到谓词命中的帧；事件行经 on_event 回调
        def read_response(timeout : Time::Span = @read_timeout, &match : Hash(String, JSON::Any) -> Bool) : Hash(String, JSON::Any)?
          deadline = Time.instant + timeout
          while Time.instant < deadline
            line = @io.gets
            return if line.nil?
            data = JSON.parse(line).as_h?
            next unless data
            return data if match.call(data)
          end
          nil
        rescue IO::TimeoutError
          nil
        end

        # 原始行读取（Pump 单读者用）：超时抛 IO::TimeoutError（调用方重试），
        # 对端关闭返回 nil。两者不能混为一谈——超时被当成断开会让界面在空闲 10 秒后自退。
        def read_line_raw(timeout : Time::Span = @read_timeout) : String?
          @io.read_timeout = timeout
          line = @io.gets
          return if line.nil?
          line.chomp
        end

        def close : Nil
          @io.close
        rescue ::Exception
          nil
        end
      end
    end
  end
end
