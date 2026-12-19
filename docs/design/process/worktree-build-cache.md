# 多 worktree 的 Crystal 构建缓存：使用方法与规范

> 适用：同一台机器上反复创建临时 worktree（含 Agent 并行开发）。
> 目标：依赖只安装一次，Crystal 编译缓存跨临时 worktree 复用；不改变分支、验收与合并规则。
> 实测环境：Windows、Crystal 1.22.1、Shards 0.20.0（2026-12-19 本机测量）。
> 平台边界：第 3 节命令在 Windows 实测；Linux / macOS 只列不变量与适配方向，未做平台验收。

## 1. 重复下载与重复编译的来源

- `shards install` 把依赖安装到当前 worktree 的 `lib/`。新 worktree 没有 `lib/`，默认每个都要重新安装。
- Crystal 1.22 的编译缓存按源文件的**绝对路径**分键。仓库换到另一条 worktree 路径，原先的 `.o` 无法复用，只能冷编译。
- 因此 `git worktree` 省掉的是检出，建目录不等于省掉构建。依赖目录或缓存目录复制过去也不会自动命中。

在 sebas 上移除这两个成本后的本机对照：冷编译约 133 秒；新 worktree 通过固定虚拟路径复用热缓存后约
53 秒。这是单机单次量级记录，不是 CI 或跨机器基准。

## 2. 三条做法

1. **依赖**：`shard.lock` 一致、`shard.yml` 的依赖声明未变、且不含 path 依赖时，在新 worktree 用目录
   junction 指向主工作树的 `lib/`；否则在该 worktree 内独立执行 `shards install`。共享的 `lib/` 视为只读，不改其中内容。
2. **固定源路径**：每条构建通道（下称 lane）固定一个未占用的盘符（如 `S:`），映射到当前活动 worktree；
   只在 `S:\` 下发起 build / spec。切到同 lane 的下一个 worktree 时替换映射，保持盘符和缓存根不变。
3. **固定编译缓存**：`CRYSTAL_CACHE_DIR` 指向仓库外的持久目录，每个并行 lane 一个独立根
   （如 `~/.sebas-cache/s`）；顺序复用同一 lane 时始终使用同一个根。第一次冷编译预热缓存，后续新
   worktree 复用热缓存。

## 3. Windows：完整操作（实测）

### 3.1 准备 worktree

```powershell
$repo  = 'C:\src\sebas'
$wt    = 'C:\src\sebas-worktrees\fix-123'
$cache = Join-Path $HOME '.sebas-cache\s'

git -C $repo fetch origin
git -C $repo worktree add -b fix/123 $wt origin/main
New-Item -ItemType Directory -Force (Join-Path $wt 'bin') | Out-Null
```

PowerShell 变量只对当前进程有效。新开终端或 Agent 每次执行新命令时，都要重新设置路径、盘符与
环境变量；不要假设上一轮的赋值还在。

### 3.2 处理依赖

先确认以下条件同时成立，再建 junction：

- 主工作树与 `$wt` 的 `shard.lock` 一致，`shard.yml` 的依赖声明没有变化；
- 没有 path 依赖；
- `$wt\lib` 尚不存在。

```powershell
cmd /c mklink /J "$wt\lib" "$repo\lib"
```

任一条件不成立（尤其分支改过依赖声明或 lock）时，不要共享，改为在该 worktree 内独立安装：

```powershell
Push-Location $wt
shards install
Pop-Location
```

`$wt\lib` 已存在时不要覆盖或先删后链；它属于该 worktree 的独立安装，继续用自己的。共享 `lib` 中
不得有指向主工作树路径的编译产物依赖；带 path 依赖的分支一律独立安装。

### 3.3 映射盘符、配置 PATH 与缓存

```powershell
subst S: $wt
$env:CRYSTAL_CACHE_DIR = $cache
New-Item -ItemType Directory -Force $cache | Out-Null
$env:PATH = 'C:\msys64\usr\bin;C:\msys64\ucrt64\bin;' + $env:PATH
Set-Location S:\
```

- 先运行 `subst` 查看现有映射。`S:` 已被其他 lane 占用时换一个空闲盘符，不要抢映射。
- 同一盘符同一时刻只服务一个 worktree、一个构建。要切到另一个 worktree，先确认没有正在进行的
  build / spec，再重新 `subst S: <新 worktree>`。
- `PATH` 中的 `C:\msys64\usr\bin` 必须排在 `ucrt64\bin` 之前，Crystal 才能找到 `sh`。MSYS2 安装
  在其他位置时换成实际路径；sqlite3 / OpenSSL / PCRE2 头文件按 [quickstart.md](quickstart.md) 的
  Crystal 工具链准备。
- Windows 下先创建 `bin`。输出目录不存在时，`crystal build -o bin/...` 可能没有产物；因此构建后
  必须检查可执行文件，不能只看退出码。

### 3.4 构建与验证

```powershell
crystal build --no-debug -o bin/sebas src/main.cr
Test-Path .\bin\sebas.exe
```

`Test-Path` 应为 `True`。第一次冷缓存编译需要数分钟（本机实测 133 秒），不要当成卡死提前中断；
同一 lane 的下一个新 worktree 使用热缓存（实测 53 秒）。需要跑 spec 时在同一个 `S:\` 下执行：

```powershell
crystal spec
```

缓存只加速编译，不构成任何验收证据。提交 PR 前仍按 [CONTRIBUTING.md](../../../CONTRIBUTING.md) 与
[AGENTS.md](../../../AGENTS.md) 跑完整的 spec、format、lint 与文档门禁。

### 3.5 收尾与移除 worktree

以下命令承接 3.1 的 `$repo`、`$wt`；新开 shell 时先重新赋值。

```powershell
Set-Location $repo
subst S: /D
cmd /c rmdir "$wt\lib"
git -C $repo worktree remove --force $wt
git -C $repo worktree prune
```

- `subst S: /D` 只在 `S:` 仍映射到自己的 `$wt` 时执行；不要解除其他 lane 的盘符。
- `cmd /c rmdir "$wt\lib"` 只在 `lib` 是指向主工作树的 junction 时执行。它是独立安装的真实目录时
  跳过这一步，交给 `git worktree remove` 处理。
- 先离开 worktree 再移除，免得目录被占用。不要在含 junction 的目录上直接做递归删除；先解除
  junction，再删 worktree。
- `--force` 会丢弃该 worktree 中未提交的改动与 `bin/` 等构建产物。未合并的改动先提交或备份。
- 缓存根可以保留给同一 lane 的下一个 worktree；确认没有构建在跑时，才清理不再需要的 lane 缓存。

## 4. 规范

### 4.1 必须

1. 每个分支或任务使用独立 worktree，从 `origin/main` 建分支；不在用户的工作目录里改文件。
2. 每条并行 lane 使用不同盘符和独立缓存根；同一时刻一个 worktree 只允许一个写入者、一个构建。
3. 只在共享条件全部满足时链接 `lib`；依赖有歧义就独立 `shards install`，不要靠旧 `lib` 猜。
4. 只在固定映射路径（如 `S:\`）下构建和跑 spec。换成物理路径等于换绝对源路径，缓存会失配。
5. 每次新命令都在进程内设置 `CRYSTAL_CACHE_DIR`、`PATH` 和工作目录；不依赖跨进程继承。
6. Windows 构建前确保 `bin` 存在、构建后确认可执行文件存在；缓存命中也必须过完整门禁。
7. 缓存放在仓库外，且一个并行 lane 一份独立根；构建进行中不删除缓存。
8. 移除 worktree 前先退出、解除盘符映射、解除 junction，再执行 `git worktree remove`；只清理自己的
   lane 和 worktree。

### 4.2 禁止

- 禁止两个构建同时共用一个盘符，或在构建中改写映射。
- 禁止对含 junction 的目录整体递归删除；禁止把主工作树的 `lib/` 当成可写安装目录。
- 禁止把 `lib/`、`bin/`、`.crystal/` 或缓存根提交进仓库。
- 禁止为了并发缓存而绕过 Implementer 的串行约束；同一角色同时只处理一个 PR、一个活动写入
  worktree（见 [implementer.md](implementer.md) 的「串行原则」）。拿不准就串行。
- 禁止把缓存当作正确性保证。缓存异常时先在独立的新缓存根复现，再判断是代码问题还是缓存问题。

## 5. 常见症状

| 症状 | 先检查 | 处理 |
|---|---|---|
| 新 worktree 仍然很慢，像冷编译 | 是否在 `S:\` 下执行；`CRYSTAL_CACHE_DIR` 是否换过或清过 | 回到固定映射路径和该 lane 的缓存根 |
| `sh: command not found`、找不到 `pkg-config` 或开发头 | MSYS2 两目录是否都在 PATH，`usr\bin` 是否在前 | 按 3.3 重排 PATH，并按 quickstart 补依赖 |
| 构建退出码为 0，但没生成 `bin\sebas.exe` | 输出目录 `bin` 是否存在 | 创建 `bin` 后重跑，并以 `Test-Path` 核对 |
| 切分支后出现难以解释的编译错误 | 先用另一个空缓存根重跑 | 新缓存仍能复现才按代码问题排查；否则清理该 lane 缓存 |
| 无法移除 worktree | 终端是否仍在 worktree 内；盘符或 junction 是否还在 | 离开目录，解除盘符与 junction，再重试 `git worktree remove` |

## 6. 平台适配边界

Linux / macOS 没有 `subst`，但三条不变量不变：共享依赖要 lock 与声明一致；所有构建必须看到同一
稳定绝对路径；缓存按并行 lane 隔离。Linux 有挂载权限时可用 bind mount 提供稳定路径；没有权限
就接受按真实路径冷编译，不要为了复用缓存要求 root。共享 `lib` 若用符号链接，删除 worktree 前
先解除链接，并确认删除操作不会跟随链接。

这些 POSIX 变体未在本仓库做过平台验收；需要时先在对应平台实测并回写本节。

## 7. 相关文档

- [quickstart.md](quickstart.md)：Crystal 工具链、各平台依赖与角色启动方式。
- [implementer.md](implementer.md)：单 Implementer 的串行原则与 PR 流程。
- [AGENTS.md](../../../AGENTS.md)：本仓 Agent 约定；[CONTRIBUTING.md](../../../CONTRIBUTING.md)：人类贡献者入口。
