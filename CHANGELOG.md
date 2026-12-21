# Changelog

本文件记录本项目的显著变更，格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [Semantic Versioning](https://semver.org/lang/zh-CN/)。

## [Unreleased]

### Added

- **Telegram 凭据三形态与 manager bot 配置（M10.2-WP6 #880）**：`TelegramAccount` 凭据三形态——`credential_refs`（新写唯一口径）> `credentials`（明文兼容）> 旧 `bot_token` 直接字段（deprecated 只读不写），`bot_username` 可选非秘密身份；`token_ref` 仅 deprecated 兼容不猜映射；`effective_bot_token` dual-read 真值；telegram 并入 `resolve_channel_credentials` 装配前解析（适配器拿真值）；缺 bot_token 的显式账号（allow_missing_credentials）不装配（Q4 口径）；`telegram.manager_bot`（token_ref + owner_user_id）只进配置与校验不进 Registry/Binding——配置期静态校验（token_ref/owner_user_id 必填、manager 指针不得与账号 credential_refs/token_ref 字面重复），getMe `can_manage_bots` 网络校验由 `ManagerProbe` 在探测期fail-closed（WP7 listener 接线共用入口）；旧 bot_token-only 配置零改动可跑 (#880)
