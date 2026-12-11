# design.md §2 目标与非目标

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§1](01-executive-summary.md) ｜ 下一节：[§3](03-core-concepts.md)

## 2. 目标与非目标

### 2.1 目标（本期设计范围）

1. **多账号**：email / 企业微信（WeCom）/ 飞书（Feishu）/ Lark / Slack 五类产品面——
   对应 `channel_type` 四种（Feishu 归 `lark` 的 platform，Slack 用 `app_token + bot_token` 命名凭据集）；
   每类支持 N 账号并存、互不串扰；接收侧优先长连接形态（免公网）。
2. **可编排**：用户以声明式 DSL 定义「触发→条件→动作」自动化；触发源覆盖 cron、消息事件、外部 webhook；动作可发消息、调工具、派 subagent、请求人工审批。
3. **多 agent**：平台内可定义多个 agent（大脑），经 binding 路由到不同账号/会话；agent 间可互发消息（带防环）；subagent 并行执行（带并发上限）。
4. **持久与恢复**：进程崩溃后从中断处精确续跑；发消息类副作用不因恢复而重复。
5. **管理面**：本地 TUI + HTTP API 双入口，账号 CRUD、编排 CRUD、审批交互、事件流订阅。
6. **个人部署友好**：单进程单二进制，Windows 优先（无 bubblewrap 场景用应用层安全策略），凭据不入明文配置。
7. **配置免重启热更新**：改配置（账号增删、路由、编排、凭据）进程不重启即生效；校验失败保旧配置不崩溃（触发→先验后换→换引用→组件重应用四正交件，§11）。
8. **插件脚本层**：裁剪 mruby 子进程执行的可选扩展模块——单文件 `.sebas-plugin` 包分发，宿主托管安装、启停、升级、回滚与卸载；脚本无直接文件/网络 IO，经 JSON-like 协议调用白名单能力（§12）。

### 2.2 非目标（scope 边界，防蔓延）

1. **不做云托管 / 多用户 SaaS**：个人平台，单用户所有（OpenClaw "shared multiplayer" 形态与 Hermes 多 profile 端用户鉴权均明确不在本期；Hermes 官方立场「A profile is a configuration, not a person」——本平台同此假设，个人使用，不做 profile 之上的多人鉴权）。
2. **不做 OpenClaw 兼容配置迁移**（旁证 §三.7：低优先级，个人新平台无此存量）。
3. **A2A 跨机协议不引入本期**：内部协作用原生 agent 间消息；A2A 留作未来跨机扩展（旁证：微软原则「内部优先原生 subagent、跨平台才 A2A」）。
4. **不做内核级沙箱**：Windows 无 bubblewrap，采用应用层策略（见 §10.4）。
5. **不改造 autobot 本身**：autobot 只作参考蓝本（可复用件按接口重写，A1-A10 见 §13）。
6. **不承诺未设计能力**：本草案中标注「未验证」「待补研」的项不构成承诺（集中列于 §15）。
7. **不做插件市场 / 不嵌 CRuby**：插件由开发者独立分发、用户从本地 `.sebas-plugin` 文件安装，不做远程市场或自动依赖下载（ZeroClaw 教训，热更新笔记 §8d）；CRuby 嵌入不做，宿主仅启动随平台交付的裁剪 mruby 解释器（§12.2）。
