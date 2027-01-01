# M12 期级 M-gate 总结与判定（收口增补 2027-01-01；Go/No-Go 待 Maintainer 裁决）

> 所属：[M12 门禁记录](m12-gate.md)（本文件为其期级分册；m12-gate.md 400 行顶格，照 [gates-m13.md](../plan/schedule/gates-m13.md) 分册先例另立）。

- 核验对象：M12 全部实现/验收包合入后的 main（`6ef817f8`＝v0.9.0 release 提交，milestone #11，45 closed / 20 open；实现 WP 全部 closed，open 仅期子卡与 accepted proposal 关账项）。m12-gate.md §1–§15 十五段自动化证据汇编齐备（M12 主期与 M12.2–M12.10 各子期），各段 No-Go 红线负例矩阵逐项未复现，各段判定行均为「Implementer 自动化验收通过；独立 Verifier 终验与 Maintainer Go/No-Go 待做」。
- 独立 Verifier 阶段二终验照 M11 先例：待本收口 PR 并入后以并后基线起独立只读进程执行（标准四条＋docs-check＋verify docs/anchors＋各段 E 条目与红线抽验），报告归 `m12-phase2-verification-report.md`，结论回填本节后由 Maintainer 签 Go/No-Go。
- **阶段二终验已完成（2027-01-02，沙箱基线 `f6bc3184`）：通过——0 阻断 / 0 应修 / 3 可留**（① §14「84 条基线」为 M12.10 行版口径、终态 main 85 条存档不改；② gate 两处「## 8」标题重号为存档编号瑕疵；③ 全量 spec 4 errors 为本机回环 socket 环境基线，与 m11-phase2 报告同文件同行号同错误类，双平台 CI 绿佐证非回归）。标准四条全绿（spec 3906 例 0 failures、ameba 1166/0、format 0、release build `sebas 0.9.0 (f6bc3184c2d8)`）、文档三门禁通过、E 抽验 13 行覆盖十五段与红线抽验十段全核真、冻结候选六组与 gate 原文一致。报告全文见 [m12-phase2-verification-report.md](m12-phase2-verification-report.md)；Go/No-Go 待 Maintainer 签字。
- 冻结候选盘点（跨段「未验证/未实测」共性归并，逐段原文见 m12-gate.md 各段对应节；**2027-01-02 Maintainer 裁决：六组均照 M10/M11 先例冻结不并入**，披露随 v0.10.0 release notes 发布须知，真机/真实环境补验通过后逐项解冻；三条件齐：本节＋README 英文限制段＋15-risks §15.1 第 26 条）：
  1. 真实外部 MCP server 兼容性与真实 OAuth 2.1 授权链（m12-gate.md §5.1/5.2；本地 fake stdio/环回 HTTP 已证协议与治理链）。
  2. 公网部署类：真实 TLS 反代/公网 HMAC 调用方联调、真实 DNS/SSRF/重定向（§5.3、§7.5）。
  3. 浏览器联调类：sebas-web 对真实 gateway 的联调、生产静态嵌入与移动端；M12.10 跨仓前端段视图回链未留证（§5.4、§14.4）。
  4. 生产长时运行类：真实 provider/health 抖动、真实 IMAP/真实语料、真实强杀崩溃时序、多实例共享 vault/高流量/时钟漂移、真实 mruby 解释器直跑、生产 CLI 归档/闲置压缩未接插件压缩器（§7.5、§10、§11、§12）。
  5. macOS 腿（CI 暂停）与 POSIX 进程树/父死联动（§5.5，各段同记）。
  6. M12.5 `config.reload` 缺口（§15 单记）；agents_d ubuntu 抖动已登记 #1321，属 CI 稳定性非功能缺口。
- 「发布检查清单（v0.10.0 前）」节尚余三项随本节推进：独立 Verifier 终验、M12 子期清零关账（期子卡与 proposal 证据关闭，随 v0.10.0 产物验收后执行）、发版说明披露未验证项与两平台资产 sha256＋裸 ubuntu:24.04 容器冒烟。
- **[x] Go（2027-01-02，Maintainer 裁决）**。依据：阶段二独立终验通过（0 阻断 / 0 应修 / 3 可留，报告见 [m12-phase2-verification-report.md](m12-phase2-verification-report.md)）；冻结候选六组照 M10/M11 先例冻结不并入、披露随 v0.10.0 release notes 发布须知；照 M11 先例走显式 release PR＋附注 tag v0.10.0（Auto Release minor 权限预检必败不走）。
