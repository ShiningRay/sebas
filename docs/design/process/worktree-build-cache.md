# 多 worktree 的 Crystal 构建缓存：使用方法与规范

> 适用：同一台机器上反复创建临时 worktree（含 Agent 并行开发）。
> 目标：依赖只安装一次，Crystal 编译缓存跨临时 worktree 复用；不改变分支、验收与合并规则。
> 实测环境：Windows、Crystal 1.22.1、Shards 0.20.0；macOS arm64、Crystal 1.22.3（2026-12-19）。
> 平台边界：第 3 节 Windows 命令与第 4 节 macOS 命令均已实测；Linux 只列不变量与适配方向，未做平台验收。

## 推荐入口：tools/sebas-worktree

LLM 与人类都不应凭记忆拼装 `subst`、`mklink`、`ln -s` 和清理顺序。仓库提供确定性入口：

```sh
# 先看计划；默认 dry-run，不创建 worktree、映射或状态文件
ruby tools/sebas-worktree prepare --branch fix/123 --lane s

# 确认计划后执行；Windows lane 用单个字母，macOS 可用命名 lane
ruby tools/sebas-worktree prepare --branch fix/123 --lane s --apply

# 构建与 spec 必须通过 run：它设置缓存/工具链环境、持 lane 锁并从稳定路径执行
ruby tools/sebas-worktree run --lane s -- crystal build --no-debug -o bin/sebas src/main.cr
ruby tools/sebas-worktree run --lane s -- crystal spec

# 查看当前映射与状态；status 永远只读
ruby tools/sebas-worktree status --lane s

# 先 dry-run，再清理；worktree 路径取 prepare 输出
ruby tools/sebas-worktree cleanup --worktree '<prepare 输出的 worktree>' --lane s
ruby tools/sebas-worktree cleanup --worktree '<prepare 输出的 worktree>' --lane s --apply
```

- 状态默认在 `~/.sebas-worktrees/`，缓存默认在 `~/.sebas-cache/`，macOS lane 默认在
  `~/.sebas-lanes/`；测试或隔离环境可用 `SEBAS_LANE_ROOT`、`SEBAS_CACHE_ROOT` 覆盖。
- helper 会比较 `shard.yml`/`shard.lock`、拒绝 path 依赖、拒绝覆盖真实目录、只清理自己创建的
  映射与依赖链接；dirty worktree 必须显式 `--force` 才能移除。
- **残留清理（M10.6 实测）**：worktree 目录被手工删除（或目录先于 cleanup 消失）后，
  `git worktree list` 仍含 prunable 条目，cleanup 不再因此早退——该场景跳过 dirty 检查与
  remove，只释放稳定路径映射（subst 盘符 / 符号链接）、prune、注销 lane（plan 标 `rescued: true`）；
  否则盘符悬空、lane 注册残留，后续同名 lane 的 prepare 一律「已映射，拒绝切换」。
- 共享 `lib` 时禁止通过 helper 执行 `shards install`，避免跨 lane 污染；需要改依赖时使用独立
  lane。缓存默认保留，不随 worktree 删除。
- 下列手动章节保留为平台原理与故障排查参考；日常操作优先使用 helper。

## 1. 重复下载与重复编译的来源

- `shards install` 把依赖安装到当前 worktree 的 `lib/`。新 worktree 没有 `lib/`，默认每个都要重新安装。
- Crystal 1.22 的编译缓存按源文件的**绝对路径**分键。仓库换到另一条 worktree 路径，原先的 `.o` 无法复用，只能冷编译。
- 因此 `git worktree` 省掉的是检出，建目录不等于省掉构建。依赖目录或缓存目录复制过去也不会自动命中。

Windows 上在 sebas 移除这两个成本后的本机对照：冷编译约 133 秒；新 worktree 通过固定虚拟路径
复用热缓存后约 53 秒。这是单机单次量级记录，不是 CI 或跨机器基准。macOS 章节记录的是缓存命中
实测，不把最小工程耗时当成 sebas 全量编译基准。

## 2. 三条做法

1. **依赖**：`shard.lock` 一致、`shard.yml` 的依赖声明未变、且不含 path 依赖时，在新 worktree 用
   Windows junction 或 macOS 符号链接指向主工作树的 `lib/`；否则在该 worktree 内独立执行
   `shards install`。共享的 `lib/` 视为只读，不改其中内容。
2. **固定源路径**：每条构建通道（下称 lane）固定一个稳定路径，Windows 使用未占用盘符（如 `S:`），
   macOS 使用 `~/.sebas-lanes/s` 符号链接；只在该路径下发起 build / spec。切到同 lane 的下一个
   worktree 时替换映射，保持稳定路径和缓存根不变。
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

## 4. macOS：完整操作（实测）

### 4.1 准备 worktree

```sh
repo="$HOME/projects/personal/sebas"
wt="${repo}-worktrees/fix-123"
lane="$HOME/.sebas-lanes/s"
cache="$HOME/.sebas-cache/s"

git -C "$repo" fetch origin
git -C "$repo" worktree add -b fix/123 "$wt" origin/main
mkdir -p "$wt/bin" "$(dirname "$lane")" "$cache"
```

路径只对当前 shell 有效。新开终端或 Agent 每次执行新命令时，都要重新设置 `repo`、`wt`、`lane`、
`cache` 与环境变量；不要假设上一轮的赋值还在。

### 4.2 处理依赖

先确认以下条件同时成立，再建符号链接：

- 主工作树与 `$wt` 的 `shard.lock` 一致，`shard.yml` 的依赖声明没有变化；
- 没有 path 依赖；
- `$wt/lib` 尚不存在，也不是已有符号链接。

```sh
if [ ! -e "$wt/lib" ] && [ ! -L "$wt/lib" ]; then
  ln -s "$repo/lib" "$wt/lib"
fi
```

任一条件不成立时，不要共享，改为在该 worktree 内独立安装：

```sh
(cd "$wt" && shards install)
```

`$wt/lib` 已存在时不要覆盖或先删后链；它属于该 worktree 的独立安装，继续用自己的。共享 `lib` 中
不得有指向主工作树路径的编译产物依赖；带 path 依赖的分支一律独立安装。

### 4.3 固定 lane、配置工具链与缓存

```sh
if [ -e "$lane" ] && [ ! -L "$lane" ]; then
  echo "refusing to replace non-symlink lane: $lane" >&2
  exit 1
fi
ln -sfn "$wt" "$lane"

OSSL="$(brew --prefix openssl@3)"   # Intel: /usr/local/opt/openssl@3；Apple Silicon: /opt/homebrew/opt/openssl@3
export CRYSTAL_LIBRARY_PATH="$OSSL/lib"
export LDFLAGS="-L$OSSL/lib"
export CPPFLAGS="-I$OSSL/include"
export PKG_CONFIG_PATH="$OSSL/lib/pkgconfig"
export CRYSTAL_CACHE_DIR="$cache"

cd "$lane"
```

- `ln -sfn` 只用于替换符号链接；上面的守卫会拒绝把真实目录替换成 lane。`OSSL` 用
  `brew --prefix openssl@3` 定位（Intel 为 `/usr/local/opt/openssl@3`，Apple Silicon 为
  `/opt/homebrew/opt/openssl@3`）；keg 不在标准位置时手动导出改用 `OSSL=/path/to/keg`，交给
  `make` 或 `tools/sebas-worktree run` 时设 `SEBAS_OPENSSL_PREFIX=/path/to/keg`。
  `tools/sebas-worktree run` 会自动注入这四件套：
  `tools/agents/lib/sebas_agents/worktree_cache.rb` 的 `openssl_env` 读 `SEBAS_OPENSSL_PREFIX`，
  否则依次探测 `/opt/homebrew/opt/openssl@3` 与 `/usr/local/opt/openssl@3`（只认 `@3`；`@4` 或
  非常规位置必须用环境变量指定）。直接调用 `crystal`（不经 `make` / `tools/sebas-worktree`）时
  仍须按上面手动导出；其余依赖按 [quickstart.md](quickstart.md) 准备。
- 同一 lane 同一时刻只服务一个 worktree、一个构建。要切到另一个 worktree，先确认没有正在进行的
  build / spec，再执行 `ln -sfn "$wt" "$lane"`。
- 必须通过 `$lane` 进入并执行构建。直接使用 `$wt` 物理路径会改变 Crystal 看到的绝对源路径，缓存无法命中。

### 4.4 构建与验证

```sh
crystal build --no-debug -o bin/sebas src/main.cr
test -x bin/sebas
crystal spec --stats
```

本机最小工程实测：第一次 build / spec 显示 `no previous .o files were reused`；把同一 lane 符号链接
切到另一份同内容 worktree 后，第二次 build / spec 均显示 `all previous .o files were reused`，
且 `__DIR__` 保持 lane 逻辑路径。该验证证明缓存复用机制可用，不代表已记录 sebas 全量编译耗时。

缓存只加速编译，不构成任何验收证据。提交 PR 前仍按 [CONTRIBUTING.md](../../../CONTRIBUTING.md) 与
[AGENTS.md](../../../AGENTS.md) 跑完整的 spec、format、lint 与文档门禁。

### 4.5 收尾与移除 worktree

以下命令承接 4.1 的 `$repo`、`$wt`、`$lane`；新开 shell 时先重新赋值。

```sh
cd "$repo"
if [ -L "$lane" ] && [ "$(readlink "$lane")" = "$wt" ]; then
  unlink "$lane"
fi
if [ -L "$wt/lib" ]; then
  unlink "$wt/lib"
fi
git -C "$repo" worktree remove --force "$wt"
git -C "$repo" worktree prune
```

- 只解除指向自己的 lane；不要删除其他 lane 的符号链接。
- `unlink "$wt/lib"` 只在该路径是符号链接时执行。它是独立安装的真实目录时跳过，交给
  `git worktree remove` 处理。
- 不要在含符号链接的目录上直接递归删除；先解除 lane 与 `lib` 链接，再删 worktree。
- `--force` 会丢弃该 worktree 中未提交的改动与 `bin/` 等构建产物。未合并的改动先提交或备份。
- 缓存根可以保留给同一 lane 的下一个 worktree；确认没有构建在跑时，才清理不再需要的 lane 缓存。

## 5. 规范

### 5.1 必须

1. 每个分支或任务使用独立 worktree，从 `origin/main` 建分支；不在用户的工作目录里改文件。
2. 每条并行 lane 使用不同稳定路径和独立缓存根；同一时刻一个 worktree 只允许一个写入者、一个构建。
3. 只在共享条件全部满足时链接 `lib`；依赖有歧义就独立 `shards install`，不要靠旧 `lib` 猜。
4. 只在固定映射路径（Windows 盘符或 macOS lane 符号链接）下构建和跑 spec。换成物理路径等于换绝对源路径，缓存会失配。
5. 每次新命令都在进程内设置 `CRYSTAL_CACHE_DIR`、`PATH` 和工作目录；不依赖跨进程继承。
6. 构建前确保 `bin` 存在、构建后确认可执行文件存在（Windows 用 `Test-Path`，macOS 用 `test -x`）；缓存命中也必须过完整门禁。
7. 缓存放在仓库外，且一个并行 lane 一份独立根；构建进行中不删除缓存。
8. 移除 worktree 前先退出、解除平台映射（盘符或 lane 符号链接）、解除依赖链接（junction 或符号链接），再执行 `git worktree remove`；只清理自己的
   lane 和 worktree。

### 5.2 禁止

- 禁止两个构建同时共用一个稳定路径，或在构建中改写映射。
- 禁止对含 junction 或符号链接的目录整体递归删除；禁止把主工作树的 `lib/` 当成可写安装目录。
- 禁止把 `lib/`、`bin/`、`.crystal/` 或缓存根提交进仓库。
- 禁止为了并发缓存而绕过 Implementer 的串行约束；同一角色同时只处理一个 PR、一个活动写入
  worktree（见 [implementer.md](implementer.md) 的「串行原则」）。拿不准就串行。
- 禁止把缓存当作正确性保证。缓存异常时先在独立的新缓存根复现，再判断是代码问题还是缓存问题。

## 6. 常见症状

| 症状 | 先检查 | 处理 |
|---|---|---|
| 新 worktree 仍然很慢，像冷编译 | 是否在固定盘符或 lane 符号链接下执行；`CRYSTAL_CACHE_DIR` 是否换过或清过 | 回到固定映射路径和该 lane 的缓存根 |
| `sh: command not found`、找不到 `pkg-config` 或开发头 | MSYS2 两目录是否都在 PATH，`usr\bin` 是否在前 | 按 3.3 重排 PATH，并按 quickstart 补依赖 |
| macOS 报 `undefined method 'ctrl=' for LibCrypto::BioMethod`，或找不到 OpenSSL 头文件/库 | `pkg-config --modversion libcrypto` 能否解析到 3.x/4.x；`PKG_CONFIG_PATH`、`OSSL`、`CRYSTAL_LIBRARY_PATH`、`LDFLAGS`、`CPPFLAGS` 是否指向实际 keg | 多半是 `PKG_CONFIG_PATH` 缺失或指向旧版本：`make` 在 macOS 会自动探测 Homebrew `openssl@3`/`@4` 并由 preflight 报错；直接 `crystal` 按 4.3 导出四件套（keg 非标准位置手动用 `OSSL=`；`make`/`tools/sebas-worktree run` 用 `SEBAS_OPENSSL_PREFIX=`） |
| 构建退出码为 0，但没生成 `bin/sebas` 或 `bin\sebas.exe` | 输出目录 `bin` 是否存在 | 创建 `bin` 后重跑，并以 `test -x` 或 `Test-Path` 核对 |
| 切分支后出现难以解释的编译错误 | 先用另一个空缓存根重跑 | 新缓存仍能复现才按代码问题排查；否则清理该 lane 缓存 |
| 无法移除 worktree | 终端是否仍在 worktree 内；盘符、junction、lane 或 `lib` 链接是否还在 | 离开目录，解除对应映射与链接，再重试 `git worktree remove` |

## 7. 平台适配边界

Linux 没有 `subst`，但三条不变量不变：共享依赖要 lock 与声明一致；所有构建必须看到同一稳定绝对
路径；缓存按并行 lane 隔离。Linux 可复用 macOS 的符号链接思路，但本仓库尚未在 Linux 做平台验收；
有挂载权限时也可用 bind mount 提供稳定路径，没有权限就接受按真实路径冷编译，不要为了复用缓存
要求 root。共享 `lib` 若用符号链接，删除 worktree 前先解除链接，并确认删除操作不会跟随链接。

Linux 变体需要先在对应平台实测并回写本节。

## 8. 相关文档

- [quickstart.md](quickstart.md)：Crystal 工具链、各平台依赖与角色启动方式。
- [implementer.md](implementer.md)：单 Implementer 的串行原则与 PR 流程。
- [AGENTS.md](../../../AGENTS.md)：本仓 Agent 约定；[CONTRIBUTING.md](../../../CONTRIBUTING.md)：人类贡献者入口。
