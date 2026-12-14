require "uri"

module Sebas
  module Providers
    # 传输守卫单点（#726 抽取；原 HttpProvider#transport_guard，CodeRabbit CWE-319）：
    # 携带凭据的请求默认拒绝明文 HTTP——远程端点必须 https；环回
    # （localhost/127.0.0.1/::1）允许 http（本地网关/测试环回）。
    # allow_insecure 显式放行远程明文 HTTP（局域网/自建 relay），由装配侧 WARN 提示风险。
    # 发送路径与模型清单拉取共用本实现，避免两套判定漂移。
    #
    # host 归一化：URI#host 对 IPv6 返回带方括号的 "[::1]"（Crystal 1.22 实测），
    # 先剥括号再比对环回表，否则环回 IPv6 被误拒（CodeRabbit）。
    module Transport
      LOOPBACK_HOSTS = {"localhost", "127.0.0.1", "::1"}

      def self.guard(uri : URI, allow_insecure : Bool) : String?
        return if uri.scheme == "https"
        host = uri.host
        # URI.parse("http:///v1").host 返回空串而非 nil，两种都按缺 host 处理。
        return "provider base_url missing host" if host.nil? || host.empty? # fail-closed
        host = host[1...-1] if host.starts_with?("[") && host.ends_with?("]")
        return if LOOPBACK_HOSTS.includes?(host)
        return if allow_insecure
        "provider endpoint '#{uri}' uses plain HTTP; refusing to send api_key (use https://; loopback http:// is allowed; set providers.<name>.allow_insecure_http: true to override at your own risk)"
      end
    end
  end
end
