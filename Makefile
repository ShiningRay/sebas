CRYSTAL ?= crystal
CRYSTAL_MIN = 1.22
CRYSTAL_MIN_MAJOR = $(firstword $(subst ., ,$(CRYSTAL_MIN)))
CRYSTAL_MIN_MINOR = $(lastword $(subst ., ,$(CRYSTAL_MIN)))
CRYSTAL_FLAGS =
BIN = bin/sebas

# GNU make 取第一个非点开头的目标为默认目标。crystal-version-check 排在 build
# 前面，必须显式钉住，否则裸 `make`（或 `make CRYSTAL=...`）只跑版本检查就退出。
.DEFAULT_GOAL := build

# Windows 工具链：MSYS make 会剥离 TMP/TEMP，native crystal/cc 拿不到可写临时目录
# （cygpath -w 给出 Windows 形式路径；POSIX 上 cygpath 不存在则回退 /tmp）
export TMP := $(shell cygpath -w /tmp 2>/dev/null || echo /tmp)
export TEMP := $(TMP)

.PHONY: build spec lint lint-build release format format-check drill clean check docs-check agents-check crystal-version-check openssl-env-check e2e

# ---------------------------------------------------------------------------
# OpenSSL / pkg-config（macOS 自动探测 + 全平台 preflight）
#
# Crystal 1.22 stdlib 用 `pkg-config --silence-errors --modversion libcrypto`
# 决定 LibCrypto::OPENSSL_VERSION；解析不到时版本退化为 "0.0.0"，
# lib/openssl_ext 2.8.5 因此走进 <1.1 分支 `crystal_bio.value.ctrl = ctrl`，
# 而 1.22 的 LibCrypto::BioMethod 是 Void，编译期报
# `undefined method 'ctrl=' for LibCrypto::BioMethod`。
#
# macOS 的 OpenSSL 开发文件不在系统路径。这里只在 Darwin 上、且没有显式
# OSSL/SEBAS_OPENSSL_PREFIX 时 pkg-config 当前解析不到 libcrypto 的情况下，
# 探测 Homebrew 带版本后缀的 keg（openssl@3 / openssl@4，排除可能指向旧版
# 1.1 的无后缀 `openssl` 软链）。只探测、绝不安装；找不到就什么都不设，交给
# openssl-env-check 报错。找到后把四件套相对已有环境前置合并（与 CI
# .github/actions/setup/action.yml 口径一致：CRYSTAL_LIBRARY_PATH / LDFLAGS /
# CPPFLAGS / PKG_CONFIG_PATH）。
# ---------------------------------------------------------------------------
SEBAS_OPENSSL_EXPLICIT := $(strip $(OSSL))
ifeq ($(SEBAS_OPENSSL_EXPLICIT),)
SEBAS_OPENSSL_EXPLICIT := $(strip $(SEBAS_OPENSSL_PREFIX))
endif

ifeq ($(OS),Windows_NT)
# Windows：MSVC + vcpkg / MSYS2 自带 OpenSSL 开发文件，不探测，preflight 跳过。
else ifeq ($(shell uname -s 2>/dev/null),Darwin)
# 输出选中的 keg 前缀；没有输出表示保持用户现有环境不变。
SEBAS_OPENSSL_AUTO := $(shell PATH="$(PATH)" PKG_CONFIG_PATH="$(PKG_CONFIG_PATH)" sh -c '\
	explicit=$$1; explicit=$${explicit%/}; found=; \
	if [ -n "$$explicit" ]; then \
		[ -f "$$explicit/lib/pkgconfig/libcrypto.pc" ] && found=$$explicit; \
	elif command -v pkg-config >/dev/null 2>&1 && pkg-config --silence-errors --modversion libcrypto >/dev/null 2>&1; then \
		exit 0; \
	else \
		candidates=; \
		brew_bin=$$(command -v brew 2>/dev/null || true); \
		if [ -n "$$brew_bin" ]; then \
			brew_prefix=$$(cd "$$(dirname "$$brew_bin")/.." 2>/dev/null && pwd || true); \
			if [ -n "$$brew_prefix" ]; then \
				candidates="$$brew_prefix/opt/openssl@3 $$brew_prefix/opt/openssl@4"; \
			fi; \
		fi; \
		candidates="$$candidates /opt/homebrew/opt/openssl@3 /opt/homebrew/opt/openssl@4 /usr/local/opt/openssl@3 /usr/local/opt/openssl@4"; \
		for dir in $$candidates; do \
			if [ -f "$$dir/lib/pkgconfig/libcrypto.pc" ]; then found=$$dir; break; fi; \
		done; \
	fi; \
	[ -n "$$found" ] && printf "%s" "$$found"' sh "$(SEBAS_OPENSSL_EXPLICIT)")
ifneq ($(strip $(SEBAS_OPENSSL_AUTO)),)
SEBAS_OPENSSL_PREFIX_FOUND := $(strip $(SEBAS_OPENSSL_AUTO))
override PKG_CONFIG_PATH := $(SEBAS_OPENSSL_PREFIX_FOUND)/lib/pkgconfig$(if $(strip $(PKG_CONFIG_PATH)),:$(PKG_CONFIG_PATH))
override CRYSTAL_LIBRARY_PATH := $(SEBAS_OPENSSL_PREFIX_FOUND)/lib$(if $(strip $(CRYSTAL_LIBRARY_PATH)),:$(CRYSTAL_LIBRARY_PATH))
override LDFLAGS := -L$(SEBAS_OPENSSL_PREFIX_FOUND)/lib$(if $(strip $(LDFLAGS)), $(LDFLAGS))
override CPPFLAGS := -I$(SEBAS_OPENSSL_PREFIX_FOUND)/include$(if $(strip $(CPPFLAGS)), $(CPPFLAGS))
export PKG_CONFIG_PATH CRYSTAL_LIBRARY_PATH LDFLAGS CPPFLAGS
endif
endif

# src/platform/keys/vault.cr 依赖 OpenSSL::Cipher#gcm_tag，该 API 自 Crystal
# 1.22.0 才进入 stdlib。旧版会把错误推迟到编译期才报 undefined method，
# 且失败面取决于编译文件集（不 require keys 的 spec 子集能过），这里提前拦截。
# 版本号按 major.minor 两段整数比较，不依赖 sort -V（BSD sort 没有）。
crystal-version-check:
	@version=$$("$(CRYSTAL)" --version 2>&1 | sed -n 's/^Crystal \([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p' | head -1); \
	set -- $$version; \
	if [ -z "$$1" ]; then \
		echo "错误：执行 $(CRYSTAL) --version 失败。需要 Crystal >= $(CRYSTAL_MIN)，见 docs/design/process/quickstart.md §1.1" >&2; \
		exit 1; \
	fi; \
	if [ "$$1" -lt "$(CRYSTAL_MIN_MAJOR)" ] || \
	   { [ "$$1" -eq "$(CRYSTAL_MIN_MAJOR)" ] && [ "$$2" -lt "$(CRYSTAL_MIN_MINOR)" ]; }; then \
		echo "错误：当前 Crystal $$1.$$2 低于 $(CRYSTAL_MIN)，编译会在 src/platform/keys/vault.cr 报 undefined method 'gcm_tag'。" >&2; \
		echo "升级：brew upgrade crystal，或用 mise（见 docs/design/process/quickstart.md §1.1）。" >&2; \
		echo "也可临时指定：make CRYSTAL=/path/to/crystal。" >&2; \
		exit 1; \
	fi

# OpenSSL 环境预检：所有调用 crystal 的编译/检查目标都依赖它。
# 要求 pkg-config 能解析 libcrypto 且版本为 3.*/4.*；Windows 跳过。
# 失败时说明症状（undefined method 'ctrl=' for LibCrypto::BioMethod）、原因
# （OPENSSL_VERSION 退化为 0.0.0）与修复方式；这里只检查，绝不安装任何东西。
openssl-env-check:
	@if [ "$(OS)" = "Windows_NT" ]; then exit 0; fi; \
	if ! command -v pkg-config >/dev/null 2>&1; then \
		echo "错误：找不到 pkg-config，Crystal 无法探测 libcrypto 版本。" >&2; \
		echo "  后果：LibCrypto::OPENSSL_VERSION 退化为 0.0.0，lib/openssl_ext 走 <1.1 分支，" >&2; \
		echo "        编译期报 undefined method 'ctrl=' for LibCrypto::BioMethod。" >&2; \
		echo "  修复（macOS）：brew install pkg-config openssl@3，然后 make OSSL=/usr/local/opt/openssl@3" >&2; \
		echo "        （Apple Silicon 为 /opt/homebrew/opt/openssl@3），或设 PKG_CONFIG_PATH=<keg>/lib/pkgconfig。" >&2; \
		echo "  修复（Linux）：安装 pkg-config 与 libssl-dev（如 sudo apt-get install pkg-config libssl-dev）。" >&2; \
		exit 1; \
	fi; \
	version=$$(pkg-config --silence-errors --modversion libcrypto 2>/dev/null || true); \
	pcfiledir=$$(pkg-config --variable=pcfiledir libcrypto 2>/dev/null || true); \
	if [ -z "$$version" ]; then \
		echo "错误：pkg-config 解析不到 libcrypto（PKG_CONFIG_PATH=$${PKG_CONFIG_PATH:-<未设置>}）。" >&2; \
		echo "  后果：Crystal 把 LibCrypto::OPENSSL_VERSION 退化为 0.0.0，lib/openssl_ext 走 <1.1 分支，" >&2; \
		echo "        编译期报 undefined method 'ctrl=' for LibCrypto::BioMethod。" >&2; \
		if [ -n "$(SEBAS_OPENSSL_EXPLICIT)" ]; then \
			echo "  注意：显式指定的 OSSL/SEBAS_OPENSSL_PREFIX=$(SEBAS_OPENSSL_EXPLICIT) 下没有 lib/pkgconfig/libcrypto.pc。" >&2; \
		fi; \
		echo "  修复（macOS）：brew install openssl@3，然后 make OSSL=/usr/local/opt/openssl@3" >&2; \
		echo "        （Apple Silicon 为 /opt/homebrew/opt/openssl@3），或设 PKG_CONFIG_PATH=<keg>/lib/pkgconfig；" >&2; \
		echo "        Makefile 已自动探测带版本后缀的 openssl@3/openssl@4 keg，但不自动安装。" >&2; \
		echo "  修复（Linux）：安装 pkg-config 与 OpenSSL 3+ 开发包（libssl-dev），必要时设 PKG_CONFIG_PATH。" >&2; \
		exit 1; \
	fi; \
	case "$$version" in \
		3.*|4.*) ;; \
		*) \
			echo "错误：pkg-config 解析到 libcrypto $$version（来源 $${pcfiledir:-未知}），需要 OpenSSL 3.x 或 4.x。" >&2; \
			echo "  旧版（如 1.1）同样会在编译期报 undefined method 'ctrl=' for LibCrypto::BioMethod。" >&2; \
			echo "  修复（macOS）：brew install openssl@3，然后 make OSSL=/usr/local/opt/openssl@3，或设 PKG_CONFIG_PATH=<keg>/lib/pkgconfig。" >&2; \
			echo "  修复（Linux）：确认 pkg-config 指向 OpenSSL 3+ 的 libcrypto.pc（安装 libssl-dev），必要时设 PKG_CONFIG_PATH。" >&2; \
			exit 1 ;; \
	esac; \
	echo "openssl: libcrypto $$version（来源 $${pcfiledir:-未知}）；PKG_CONFIG_PATH=$(PKG_CONFIG_PATH)；CRYSTAL_LIBRARY_PATH=$(CRYSTAL_LIBRARY_PATH)；LDFLAGS=$(LDFLAGS)；CPPFLAGS=$(CPPFLAGS)"

build: crystal-version-check openssl-env-check
	@mkdir -p $(dir $(BIN))
	"$(CRYSTAL)" build $(CRYSTAL_FLAGS) -o $(BIN) src/main.cr

spec: crystal-version-check openssl-env-check
	"$(CRYSTAL)" spec

# 文档自检：死链、失效行号锚、单文件体量。只用 Ruby 标准库。
docs-check:
	ruby tools/check_docs.rb

# Agent 流程工具：策略层单测 + 文档示例与实现一致性。均不访问网络。
# 测试清单由 tools/tests/ 的目录结构推导（tools/tests/run.rb），
# 新增测试文件不需要再改本目标，也不会因为漏改而静默不跑。
agents-check:
	ruby tools/tests/run.rb

# ameba 是 development dependency；未构建时先构建，再运行
lint: lint-build
	./bin/ameba

lint-build: crystal-version-check openssl-env-check
	@mkdir -p bin
	"$(CRYSTAL)" build -o bin/ameba lib/ameba/bin/ameba.cr

release: crystal-version-check openssl-env-check
	@mkdir -p $(dir $(BIN))
	"$(CRYSTAL)" build --release --progress -o $(BIN) src/main.cr

# M0-WP8 强杀演练：构建 release 后跑门禁演练 spec（taskkill /F ≈ SIGKILL 口径）
drill: release
	"$(CRYSTAL)" spec spec/platform/cli/gateway_spec.cr

format:
	"$(CRYSTAL)" tool format

format-check: crystal-version-check openssl-env-check
	"$(CRYSTAL)" tool format --check

# 与 CI 对齐的三道门禁
check: format-check spec lint

# 顶层 e2e 执行面的静态检查（M6.9-WP2 #534）：spec 侧隔离性（不许直连真实服务、
# 不许依赖 e2e/）、e2e/cases 可编译、e2e/ 与 spec/ 格式。编译并加载顶层代码（常量初始化会执行），不执行任何 example。
# 故意不并入 check：真实服务用例永远不可能在 CI 上跑，把它塞进必检会让门禁
# 要么假绿要么永远红。CI 里由独立的 e2e static job 调本目标（见 ci.yml）。
e2e: crystal-version-check openssl-env-check
	"$(CRYSTAL)" tool format --check e2e spec
	ruby tools/tests/run.rb e2e
	@set -e; \
	if ls e2e/cases/*.cr >/dev/null 2>&1; then \
		echo "e2e: 编译检查 e2e/cases（--dry-run：加载顶层代码但不执行 example）"; \
		"$(CRYSTAL)" spec --dry-run --no-color e2e/cases; \
	else \
		echo "e2e: e2e/cases 还没有用例（M6.9-WP3 交付），跳过编译检查"; \
	fi

clean:
	rm -rf bin lib .shards
