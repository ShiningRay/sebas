# Crystagiri 与传输守卫可行性核验（M7.6-WP0 spike，issue #480）

> 结论先行：Crystagiri 可用，但**不能按「拿到 `Tag#content` 就完事」的方式用**；
> IP 钉扎（§9.1 第 4 条）在 Crystal 1.22.3 上有可编译的最小实现，已用本地 TLS 服务实测通过。
> 本次核验在本机（Windows / MSYS2 UCRT64 / Crystal 1.22.3）实跑，Linux 与 macOS
> 未实测——本文第 3 节的表格如实标注，CI 不因本卡新增作业。

## 0. 执行摘要

| 待验问题 | 结论 | 对 WP1/WP2 的影响 |
|---|---|---|
| Crystagiri 在三平台可编译可用 | Windows 实测通过；Linux/macOS 未实测 | WP2 可按定论接入，但首张 PR 须在 CI 三平台跑一次 |
| Crystagiri 需要的 C 库 | **不需要额外 C 库**（纯 Crystal + Crystal `xml` 的 libxml2） | 不必在 CI setup 里加 gumbo/lexbor |
| `Tag#content` 是否满足「保留块级边界」 | **不满足**（`<p>` 之间无分隔，`<br>` 丢失） | WP2 必须自行遍历子节点，不得依赖 `content` |
| `Tag#content` 是否剔除 `<script>`/`<style>` | **不剔除**（脚本文本会被拼进正文） | §9.2 的「删除 script/style」必须由我们实现 |
| 畸形 HTML 是否抛异常 | 不抛，libxml2 走恢复模式 | 无需额外容错包装，但需断言「空结果 ≠ 原文」 |
| IP 钉扎是否可行 | **可行**，`HTTP::Client.new(io, host, port)` + 预连 TLS IO | WP1 按此实现，不得退回「先查 DNS 再让 HTTP::Client 自行解析」 |

## 1. Crystagiri 依赖与版本状态

`shards install` 输出：

```
W: Shard "crystagiri" version (0.3.4) doesn't match tag version (0.3.5)
```

`lib/crystagiri/shard.yml` 自述 `crystal: 0.20.1`，**无 dependencies 段**——它不是
Readability 库，也不绑定 gumbo/lexbor：

- 解析走 Crystal 自带 `xml` shard（libxml2），
- `Crystagiri::HTML.from_html` 只做 `HTTP::Client` 拉取与 `XML::Node` 包装。

本机 `pacman -Ss gumbo` 虽有 `mingw-w64-gumbo-parser 0.14.1`，**未安装、也不需要**。

结论：引入 Crystagiri 不增加三平台构建链负担（libxml2 Crystal 自带就依赖）；
但版本漂移（tag 0.3.5 vs 声明 0.3.4）意味着 `shard.yml` 里应**钉精确版本**，
不写 `~>` 浮动范围。

## 2. 提取能力实测（决定 WP2 的实现形态）

测试输入与实测输出：

| 输入 | `Tag#content` 实测 | 判定 |
|---|---|---|
| `<article><h1>Hello</h1><p>Body text.</p><script>evil()</script></article>` | `HelloBody text.evil()` | 脚本文本泄漏，标题与正文粘连 |
| `<p>Para two<br>continues` | `Para twocontinues` | 软换行丢失 |
| `<p>first</p><p>second</p>` | `firstsecond` | 块级边界丢失 |
| 真实页面样例（标题+两段+代码块） | `Title — here\nPara one with bold and link.\nPara twocontinues\ndef f; end` | 仅源文件里的字面换行被保留 |

结论（WP2 的硬约束）：

1. `Tag#content` = `XML::Node#text`，是**全部后代文本直接拼接**，既不做块分隔也不做噪声剔除。
2. WP2 的正文提取必须自行遍历候选根的子节点：块级元素（`p`/`div`/`li`/`pre`/`h1-6`）
   产出换行边界，`pre`/`code` 原文照抄，`script`/`style`/`nav`/`footer`/`aside`/`form`
   与常见隐藏节点在遍历时剪掉。
3. 候选根顺序仍是 §9.2 的 `article` → `main` → `[role=main]` → `body`；
   在无 `article`/`main` 的表格布局页（HN 风格实测 `body="Hacker NewsStory"`）里
   `body` 兜底是**真实会走到**的路径，不能当成理论分支。
4. 畸形 HTML 不抛异常（未闭合 `<p>`、void `<br>`、只有属性的 `<img>` 均正常返回），
   因此 `empty_extraction` 的判定不能靠捕获异常，只能靠「提取结果为空」这条事实。

## 3. 三平台结论

| 平台 | 编译 | 运行 | 依据 |
|---|---|---|---|
| Windows（MSYS2 UCRT64，Crystal 1.22.3） | 通过 | 通过 | 本机 `shards install` + 解析/提取用例实跑 |
| Linux | **未实测** | **未实测** | 本机无 Linux 环境；本卡不新增 CI 作业 |
| macOS | **未实测** | **未实测** | 同上 |

风险处置：Crystagiri 无 C 依赖、只用 libxml2，三平台理论同构；但「理论同构」不算证据，
**WP2 的首次 PR 必须在 CI 三平台各跑一次解析用例**，失败则回退备选解析器
（自写 `XML::Node` 遍历，等价于 WP2 本就要做的子节点遍历，成本增量很小）。

## 4. IP 钉扎最小可编译实现

关键事实（Crystal 1.22.3）：

- `TCPSocket.new(Socket::IPAddress, port, ...)` **不存在**，必须传 `addr.address, addr.port`。
- `Socket::Family` 没有 `ipv4?`，私有网段判定用 `family == Socket::Family::INET` 分支。
- 全量解析：`Socket::Addrinfo.resolve(host, port, type: Socket::Type::STREAM) { |ai| ai.ip_address }`，
  按 `{address, family}` 去重后**逐条**过私有/环回/链路本地/保留/元数据判定。
- `HTTP::Client.new(io, host, port)` 是官方支持的注入构造器（内部 `@reconnect = false`），
  用它把「已连到已校验 IP 的 TLS IO」交给 HTTP 层，即可做到**同一解析结果内钉扎**。

```crystal
# 1) 全量解析并校验（任何一条命中私网即拒绝，除非 host 命中 allowed_hosts）
addrs = Socket::Addrinfo.resolve(host, port, type: Socket::Type::STREAM) { |ai| ai.ip_address }
addrs = addrs.uniq { |a| {a.address, a.family} }
allowed = target.allowed_hosts.includes?(host)
addrs.each { |a| reject_private!(a, exempt: allowed) }
raise "no usable address" if addrs.empty?

# 2) 连到已校验的 IP，Host/SNI/证书校验仍用逻辑域名
addr  = addrs.first
tcp   = TCPSocket.new(addr.address, addr.port, connect_timeout: 5.seconds)
ctx   = OpenSSL::SSL::Context::Client.new
ctx.ca_certificates = ca_bundle_path        # Windows 见 §5
tls   = OpenSSL::SSL::Socket::Client.new(tcp, context: ctx, sync_close: true, hostname: host)
client = HTTP::Client.new(tls, host, addr.port)
begin
  client.exec("GET", path, headers) { |response| ... }   # 不再发生第二次 DNS
ensure
  client.close
end
```

实测（本地 TLS 桩服务，证书 `subjectAltName=DNS:pinned.local`）：

```
pinned_correct_host=OK status=200 body="pinned-ok" host_header=pinned.local:62236
pinned_wrong_host=REJECTED(OpenSSL::SSL::Error)
```

第一行证明 TCP 连的是被校验的 IP、`Host` 头与 SNI 用的是逻辑域名；
第二行证明证书校验没有被钉扎绕过（连 IP 但以别的域名握手会被拒）。
重定向仍按 §9.1 第 5 条每条重新走完整流程，不复用已校验地址。

## 5. Windows 上必须显式给 CA（环境结论，非产品缺陷）

本机 MSYS2 UCRT64 的 OpenSSL 没有在 Crystal 默认查找路径上放 CA 存储：
plain `HTTP::Client.get("https://example.com")` 直接
`SSL_connect: error:0A000086:SSL routines::certificate verify failed`；
设 `SSL_CERT_FILE` 无效；显式 `ctx.ca_certificates = "C:/msys64/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem"`
（注意是 **msys64 根下的 etc**，不是 `ucrt64/etc`）后握手通过。

对 WP1/WP2 的要求：`web.fetch` 的连接层不得假设环境已配好 CA——
要么读配置/`SSL_CERT_FILE` 指向的 CA 文件，要么在启动时探测并给出可读的失败原因；
Linux/macOS 的系统 CA 路径不受此影响。

## 6. 未验证清单

- Linux/macOS 上的 Crystagiri 编译与运行（见第 3 节，交由 WP2 首次 PR 的 CI 覆盖）。
- Crystagiri 对超大页面（>10 MB）的解析耗时与内存（本卡未压测，WP2 的截断上限需实测标定）。
- 搜索 provider 侧的真实 API（WP3 范围，本卡不涉及）。
