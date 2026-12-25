#!/usr/bin/env bash
#
# ZWRT 全机型本地编译脚本（兼容 Debian / Ubuntu）
# 参考 .github/workflows/build-firmware.yml：
#   - 机型清单见 configs/targets.json，所有机型共用 configs/base.config，
#     各机型在 configs/<key>.config 中选择目标设备，支持 FTTR 的机型开启 zte-fttrd
#   - 每次运行都会拉取 fxfall/ZWRT next 最新提交并重置工作区
#   - 复用 .ccache 与 dl 缓存，产物统一放入一个目录
#   - 生成汇总发布说明，并自动创建 / 更新一个 GitHub Release（tag 为 ZWRT-BUILD-日期）
#
# 用法:
#   ./build.sh [选项] [all|<key>...]     # 默认 all
#
# 常用环境变量:
#   GITHUB_TOKEN / GH_TOKEN   GitHub Token（release 权限）；也可先 gh auth login
#   GITHUB_REPOSITORY         owner/repo（默认从当前仓库 origin 推断）
#   ZWRT_DIR                  上游源码目录（默认 $HOME/ZWRT）
#   RELEASE_DIR               产物输出目录（默认 <脚本目录>/release）
#   JOBS                      并行编译数（默认 nproc）
#
# 注意：不要用 sudo 运行整个脚本（脚本仅在安装 apt 依赖时自动调用 sudo）。
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TARGETS_JSON="$SCRIPT_DIR/configs/targets.json"
ZWRT_DIR="${ZWRT_DIR:-$HOME/ZWRT}"
RELEASE_DIR="${RELEASE_DIR:-$SCRIPT_DIR/release}"
NOTES_DIR="$RELEASE_DIR/.notes"
UPSTREAM_REPO="${UPSTREAM_REPO:-https://github.com/fxfall/ZWRT.git}"
UPSTREAM_REF="${UPSTREAM_REF:-next}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 1)}"
DO_UPLOAD=1
SKIP_DEPS=0

export CCACHE_COMPILERCHECK="${CCACHE_COMPILERCHECK:-content}"
export CCACHE_SLOPPINESS="${CCACHE_SLOPPINESS:-file_macro,locale,time_macros}"
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-2G}"

declare -A T_NAME T_BASE T_CONFIG T_MODEL T_TARGET_DIR T_IMAGE_PREFIX
declare -A T_SYSUPGRADE T_INITRAMFS_SUFFIX T_FTTR
TARGET_KEYS=()
RELEASE_FILES=()

usage() {
	cat <<'EOF'
用法: ./build.sh [选项] [目标...]

目标:
  all        编译 configs/targets.json 中的全部机型（默认）
  <key>      仅编译指定机型 key（如 sk-d840n、g7615av5、ac2100）

选项:
  -j, --jobs N   并行编译任务数（默认 nproc）
  --no-upload    只编译，不发布 GitHub Release
  --skip-deps    跳过 Debian/Ubuntu 依赖检查与安装
  -h, --help     显示本帮助

环境变量:
  GITHUB_TOKEN / GH_TOKEN   GitHub Token（需要 repo / contents 写权限）
  GITHUB_REPOSITORY         owner/repo（默认从当前仓库 origin 推断）
  ZWRT_DIR                  上游源码目录（默认 $HOME/ZWRT，每次构建都会 fetch + reset 到最新 next）
  RELEASE_DIR               固件产物目录（默认 <脚本目录>/release）
  JOBS                      并行编译数（默认 nproc）
EOF
}

log() { printf '\n==> %s\n' "$*"; }
warn() { printf '警告: %s\n' "$*" >&2; }
die() { printf '错误: %s\n' "$*" >&2; exit 1; }

run_root() {
	if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
		"$@"
	else
		command -v sudo >/dev/null 2>&1 || die "需要 root 权限安装依赖，但未找到 sudo"
		sudo "$@"
	fi
}

detect_repo_slug() {
	local url
	url="$(git -C "$SCRIPT_DIR" remote get-url origin 2>/dev/null || true)"
	[[ -n "$url" ]] || return 0
	url="${url%.git}"
	printf '%s\n' "$url" | sed -E \
		-e 's#^https?://github\.com/##' \
		-e 's#^git@github\.com:##' \
		-e 's#^ssh://git@github\.com/##' \
		-e 's#/$##'
}

load_targets() {
	[[ -f "$TARGETS_JSON" ]] || die "缺少机型清单: $TARGETS_JSON"
	command -v python3 >/dev/null 2>&1 || die "缺少 python3，无法读取机型清单"
	local k name base cfg model target_dir image_prefix sysup initramfs fttr
	# 使用 | 而非制表符分隔：IFS 为空白字符时 read 会合并连续的空字段（如 AC2100 的 base 为空）
	while IFS='|' read -r k name base cfg model target_dir image_prefix sysup initramfs fttr; do
		[[ -n "$k" ]] || continue
		TARGET_KEYS+=("$k")
		T_NAME["$k"]="$name"
		T_BASE["$k"]="$base"
		T_CONFIG["$k"]="$cfg"
		T_MODEL["$k"]="$model"
		T_TARGET_DIR["$k"]="$target_dir"
		T_IMAGE_PREFIX["$k"]="$image_prefix"
		T_SYSUPGRADE["$k"]="$sysup"
		T_INITRAMFS_SUFFIX["$k"]="$initramfs"
		T_FTTR["$k"]="$fttr"
		[[ -f "$SCRIPT_DIR/$cfg" ]] || die "缺少机型配置文件: $cfg"
		[[ -z "$base" || -f "$SCRIPT_DIR/$base" ]] || die "缺少通用配置文件: $base"
	done < <(python3 - "$TARGETS_JSON" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
for t in data["targets"]:
    fields = [
        t["key"],
        t["name"],
        t.get("base", ""),
        t["config"],
        t["model"],
        t["target_dir"],
        t["image_prefix"],
        "true" if t.get("sysupgrade") else "false",
        t["initramfs_suffix"],
        "true" if t.get("fttr") else "false",
    ]
    assert all("|" not in str(f) for f in fields), t["key"]
    print("|".join(str(f) for f in fields))
PY
)
	[[ ${#TARGET_KEYS[@]} -gt 0 ]] || die "机型清单为空: $TARGETS_JSON"
	RELEASE_TAG_PREFIX="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8")).get("release_tag_prefix", "ZWRT-BUILD"))' "$TARGETS_JSON")"
}

ensure_deps() {
	if [[ $SKIP_DEPS -eq 1 ]]; then
		return 0
	fi

	local os_ids
	os_ids="$(. /etc/os-release 2>/dev/null && printf '%s %s' "${ID:-}" "${ID_LIKE:-}")"
	[[ -n "$os_ids" ]] || die "无法读取 /etc/os-release"
	if [[ " $os_ids " != *" debian "* && " $os_ids " != *" ubuntu "* ]]; then
		die "仅支持 Debian / Ubuntu（当前系统: ${os_ids}）"
	fi
	command -v apt-get >/dev/null 2>&1 || die "未找到 apt-get"

	local deps=(
		ack antlr3 asciidoc autoconf automake autopoint binutils bison
		build-essential bzip2 ccache clang cmake cpio curl
		device-tree-compiler file flex gawk gettext gcc-multilib g++-multilib
		git gperf haveged help2man intltool lib32gcc-s1 libc6-dev-i386
		libelf-dev libglib2.0-dev libgmp3-dev libltdl-dev libmpc-dev
		libmpfr-dev libncurses-dev libpython3-dev libreadline-dev libssl-dev
		libtool libyaml-dev lld llvm ninja-build p7zip p7zip-full patch
		pkgconf python3 python3-pip python3-ply python3-docutils
		python3-pyelftools qemu-utils re2c rsync scons squashfs-tools
		subversion swig texinfo time uglifyjs upx-ucl unzip wget xmlto
		xsltproc xxd zlib1g-dev zstd
	)

	local missing=() p
	for p in "${deps[@]}"; do
		if ! dpkg -s "$p" >/dev/null 2>&1; then
			missing+=("$p")
		fi
	done
	[[ ${#missing[@]} -eq 0 ]] && return 0

	log "安装缺失的构建依赖（${#missing[@]} 个）"
	run_root env DEBIAN_FRONTEND=noninteractive apt-get update -y \
		|| die "apt-get update 失败"
	if ! run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"; then
		warn "批量安装失败，尝试逐个安装可用包"
		for p in "${missing[@]}"; do
			run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "$p" \
				|| warn "跳过不可用包: $p"
		done
	fi

	for p in git make gcc ccache python3 curl wget; do
		command -v "$p" >/dev/null 2>&1 || die "缺少必需命令: $p"
	done
}

fetch_upstream() {
	log "同步上游 ZWRT（$UPSTREAM_REF）-> $ZWRT_DIR"
	if [[ ! -d "$ZWRT_DIR/.git" ]]; then
		mkdir -p "$(dirname -- "$ZWRT_DIR")"
		git clone --single-branch -b "$UPSTREAM_REF" "$UPSTREAM_REPO" "$ZWRT_DIR"
	else
		git -C "$ZWRT_DIR" fetch "$UPSTREAM_REPO" \
			"+refs/heads/${UPSTREAM_REF}:refs/remotes/origin/${UPSTREAM_REF}"
		# 保留 dl/.ccache/build_dir/staging_dir 等未跟踪缓存，只重置跟踪文件
		git -C "$ZWRT_DIR" checkout -f -B "$UPSTREAM_REF" "origin/${UPSTREAM_REF}"
		git -C "$ZWRT_DIR" reset --hard "origin/${UPSTREAM_REF}"
	fi
	ZWRT_SHA="$(git -C "$ZWRT_DIR" rev-parse --short=11 HEAD)"
	log "上游当前提交: $(git -C "$ZWRT_DIR" log -1 --format='%h %s')"
}

prepare_overlay_and_feeds() {
	log "准备 feeds 与自定义 rootfs 文件"
	cd "$ZWRT_DIR"

	cp feeds.conf.default feeds.conf
	echo "src-git vantage https://github.com/anothaDev/luci-theme-vantage.git" >> feeds.conf

	mkdir -p files
	cp -a "$SCRIPT_DIR/files/." files/
	# 避免 Windows 检出的 CRLF 破坏 uci-defaults / apk 源配置
	find files -type f -exec sed -i 's/\r$//' {} +

	# Vantage 官方签名源密钥（校验哈希与 workflow 一致）
	mkdir -p files/etc/apk/keys
	local key
	key="$(mktemp)"
	curl -fsSL --retry 3 -o "$key" \
		https://anothadev.github.io/luci-theme-vantage/vantage-signing.pem
	echo "c8a6c83eeb49ca2407932fb5e95785776128cef87db75ebaea0fe4171eee2157  $key" \
		| sha256sum -c -
	cp "$key" files/etc/apk/keys/vantage-signing.pem
	rm -f "$key"

	# 固件在线升级检查当前仓库的 GitHub Releases
	mkdir -p files/etc/config
	printf "config fwupdate 'main'\n\toption auto_check '1'\n\toption repo '%s'\n" \
		"${GITHUB_REPO:-}" > files/etc/config/fwupdate

	./scripts/feeds update -a
	./scripts/feeds install -a
}

generate_release_notes() {
	local key="$1" out_dir="$2" model="$3" target_dir="$4" image_prefix="$5"
	local initramfs_suffix="$6" rev="$7" has_sysupgrade="$8"
	local build_time pkg_count notes_file meta_file
	build_time="$(TZ='Asia/Shanghai' date +'%Y-%m-%d %H:%M')"
	pkg_count="$(grep -c . "$out_dir/packages-${model}.txt" || true)"
	notes_file="$NOTES_DIR/${key}.md"
	meta_file="$NOTES_DIR/${key}.json"

	TARGET_KEY="$key" \
	TARGET_MODEL="$model" \
	TARGET_DIR="$target_dir" \
	IMAGE_PREFIX="$image_prefix" \
	INITRAMFS_SUFFIX="$initramfs_suffix" \
	FW_REV="$rev" \
	HAS_SYSUPGRADE="$has_sysupgrade" \
	STAMP="$STAMP" \
	BUILD_TIME="$build_time" \
	PKG_COUNT="$pkg_count" \
	OUT_DIR="$out_dir" \
	NOTES_FILE="$notes_file" \
	META_FILE="$meta_file" \
	ZWRT_PATH="$ZWRT_DIR" \
	REPO_SLUG="${GITHUB_REPO:-local/unknown}" \
	CFG_SHA="$CFG_SHA" \
	ZWRT_SHA="$ZWRT_SHA" \
	python3 - <<'PY'
import json
import os
import pathlib
import re

key = os.environ["TARGET_KEY"]
model = os.environ["TARGET_MODEL"]
target_dir = os.environ["TARGET_DIR"]
image_prefix = os.environ["IMAGE_PREFIX"]
initramfs_suffix = os.environ["INITRAMFS_SUFFIX"]
rev = os.environ.get("FW_REV", "")
stamp = os.environ.get("STAMP", "")
build_time = os.environ.get("BUILD_TIME", "")
pkg_count = os.environ.get("PKG_COUNT", "0")
has_sysupgrade = os.environ.get("HAS_SYSUPGRADE") == "true"
out_dir = pathlib.Path(os.environ["OUT_DIR"])
zwrt_dir = pathlib.Path(os.environ["ZWRT_PATH"])
repo = os.environ.get("REPO_SLUG", "")
cfg_sha = os.environ.get("CFG_SHA", "")
zwrt_sha = os.environ.get("ZWRT_SHA", "")

manifest_path = out_dir / f"packages-{model}.txt"
manifest_lines = [line.strip() for line in manifest_path.read_text(encoding="utf-8").splitlines() if line.strip()]
installed = [line.split(" - ", 1)[0].strip() for line in manifest_lines]

profiles_path = zwrt_dir / "bin" / "targets" / target_dir / "profiles.json"
profile = json.loads(profiles_path.read_text(encoding="utf-8")) if profiles_path.is_file() else {}
version_number = profile.get("version_number") or "25.12-SNAPSHOT"
default_pkgs = set(profile.get("default_packages", []))
dev = profile.get("profiles", {}).get(model, {})
default_pkgs.update(dev.get("default_packages", []))
default_pkgs.update(dev.get("device_packages", []))

exclude_prefix = re.compile(
    r"^(kmod-|lib|kernel|firmware|ucode|luci-i18n-|luci-mod-|luci-proto-|luci-lib-|"
    r"apk-|procd|rpcd|ubus|ubox|uhttpd|ppp|odhcp|ip-|iputils-|wpad|hostapd|iw-|wifi-|leds-)"
)
exclude_exact = {
    "base-files", "busybox", "ca-bundle", "curl", "getrandom", "jsonfilter",
    "jshn", "resolveip", "shellsync", "ubi-utils", "nand-utils", "ethtool",
    "i2c-tools", "mdio-tools", "iwinfo", "autocore", "cpufreq", "block-mount",
    "logd", "urandom-seed", "urngd", "zlib", "6in4", "6rd", "ds-lite", "gre",
    "xfrm", "npu-qos", "sqm-npu-policy", "wireguard-tools", "openssh-sftp-server",
    "dropbear", "default-settings", "openwrt-keyring", "usign", "uci", "mtd",
    "netifd", "fstools", "fwtool", "firewall4", "nftables-json", "dnsmasq-full",
    "procd-seccomp", "kernel", "cgi-io", "jansson4", "ubusd", "uclient-fetch",
    "luci", "luci-base", "luci-light",
}
plugins = sorted(
    p for p in installed
    if p not in default_pkgs and not exclude_prefix.match(p) and p not in exclude_exact
)
luci_ui = sorted(p for p in installed if re.match(r"^luci-(app|theme)-", p))

def fmt(items):
    return "、".join(items) if items else "无"

version = f"{version_number}-{stamp}"
sysup = f"{image_prefix}-{model}-squashfs-sysupgrade-{rev}.bin"
initramfs = f"{image_prefix}-{model}-{initramfs_suffix}"

lines = [
    f"## {model}",
    "",
    "| 项目 | 值 |",
    "| --- | --- |",
    f"| 机型 | `{model}` |",
    "| 管理地址 | http://192.168.1.1:80/ |",
    "| 登录用户 | `root` |",
    "| 登录密码 | 空密码（首次登录时密码框留空即可，SSH 同样免密） |",
    f"| 固件版本 | `{version}` |",
    f"| 编译时间 | {build_time} |",
    f"| 源码 | `fxfall/ZWRT@{zwrt_sha}`（ref `next`） |",
    f"| 配置仓库 | `{repo}@{cfg_sha}` |",
    "| 触发方式 | 本地编译 |",
    "",
    "### 编入的插件",
    "",
    f"- **插件清单**：{fmt(plugins)}",
    f"- **LuCI 界面**：{fmt(luci_ui)}",
    f"- **完整包清单**：附件 `packages-{model}.txt`（{pkg_count} 项，含机型默认包）",
    "",
    "### 产物说明",
    "",
]
if has_sysupgrade:
    lines.append(f"- `{sysup}`：系统内升级用")
lines.append(f"- `{initramfs}`：initramfs 引导镜像（首次刷入 / 救援用）")
lines += [
    "",
    "刷机有风险，务必确认机型匹配，并保留原厂固件备份；刷入后首次登录建议立刻修改密码。",
    "",
]

note = pathlib.Path(os.environ["NOTES_FILE"])
note.write_text("\n".join(lines), encoding="utf-8")
meta = {
    "key": key,
    "model": model,
    "target_dir": target_dir,
    "image_prefix": image_prefix,
    "initramfs_suffix": initramfs_suffix,
    "has_sysupgrade": has_sysupgrade,
    "sysupgrade": sysup if has_sysupgrade else "",
    "initramfs": initramfs,
    "manifest": f"packages-{model}.txt",
    "revision": rev,
    "notes": str(note),
}
pathlib.Path(os.environ["META_FILE"]).write_text(
    json.dumps(meta, ensure_ascii=False), encoding="utf-8"
)
PY
}

combine_release_notes() {
	local out="$RELEASE_DIR/release-notes.md"
	RELEASE_TAG="$RELEASE_TAG" \
	NOTES_DIR="$NOTES_DIR" \
	OUT_NOTES="$out" \
	REPO_SLUG="${GITHUB_REPO:-local/unknown}" \
	CFG_SHA="$CFG_SHA" \
	python3 - <<'PY'
import json
import os
import pathlib
from datetime import datetime
from zoneinfo import ZoneInfo

notes_dir = pathlib.Path(os.environ["NOTES_DIR"])
metas = sorted(
    (json.loads(p.read_text(encoding="utf-8")) for p in notes_dir.glob("*.json")),
    key=lambda m: m["key"],
)
build_time = datetime.now(ZoneInfo("Asia/Shanghai")).strftime("%Y-%m-%d %H:%M")
tag = os.environ["RELEASE_TAG"]
repo = os.environ.get("REPO_SLUG", "")
cfg_sha = os.environ.get("CFG_SHA", "")

lines = [
    f"# ZWRT 固件合集 · {tag}",
    "",
    "| 项目 | 值 |",
    "| --- | --- |",
    f"| 发布标签 | `{tag}` |",
    f"| 机型数量 | {len(metas)} 款 |",
    f"| 编译时间 | {build_time} |",
    f"| 配置仓库 | `{repo}@{cfg_sha}` |",
    "| 触发方式 | 本地编译 |",
    "",
    "## 机型与产物总览",
    "",
    "| 机型 | 系统升级包 | 内存版镜像 | 包清单 |",
    "| --- | --- | --- | --- |",
]
for m in metas:
    lines.append(
        f"| `{m['model']}` | `{m['sysupgrade']}` | `{m['initramfs']}` | `{m['manifest']}` |"
    )
lines += ["", "## 各机型详情", ""]
for m in metas:
    note = pathlib.Path(m["notes"])
    if note.is_file():
        lines.append(note.read_text(encoding="utf-8").rstrip())
        lines.append("")

out = pathlib.Path(os.environ["OUT_NOTES"])
out.write_text("\n".join(lines), encoding="utf-8")
print(out.read_text(encoding="utf-8"))
PY
}

cleanup_old_releases() {
	local api="https://api.github.com"
	local auth=(
		-H "Authorization: Bearer ${GITHUB_AUTH_TOKEN}"
		-H "Accept: application/vnd.github+json"
		-H "X-GitHub-Api-Version: 2022-11-28"
		-H "User-Agent: local-build-script"
	)
	local tmp resp code
	tmp="$(mktemp -d)"
	resp="$tmp/releases.json"

	log "清理旧的 ZWRT-BUILD Release 与标签"
	code="$(curl -sS -o "$resp" -w '%{http_code}' "${auth[@]}" \
		"$api/repos/$GITHUB_REPO/releases?per_page=100" || true)"
	if [[ "$code" != "200" ]]; then
		warn "查询 Releases 失败（HTTP $code），跳过旧 Release 清理"
		rm -rf "$tmp"
		return 0
	fi

	local rid rtag rcode
	while IFS=$'\t' read -r rid rtag; do
		[[ -n "$rid" ]] || continue
		log "删除旧 Release: $rtag"
		rcode="$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE "${auth[@]}" \
			"$api/repos/$GITHUB_REPO/releases/$rid" || true)"
		if [[ "$rcode" == "204" ]]; then
			# 删除 Release 后同步清理对应标签（标签可能已不存在，忽略失败）
			curl -sS -o /dev/null -X DELETE "${auth[@]}" \
				"$api/repos/$GITHUB_REPO/git/refs/tags/$rtag" || true
		else
			warn "删除旧 Release $rtag 失败（HTTP $rcode）"
		fi
	done < <(python3 - "$resp" "$RELEASE_TAG_PREFIX" <<'PY'
import json
import re
import sys

releases = json.load(open(sys.argv[1], encoding="utf-8"))
prefix = re.escape(sys.argv[2])
pat = re.compile(rf"^{prefix}-[0-9]{{8}}$|^((skyworth_sk-d840n|xiaomi_mi-router-ac2100)(-[0-9]{{6}}-[0-9]{{4}})?)$")
for rel in releases:
    tag = rel.get("tag_name", "")
    if pat.match(tag):
        print(f"{rel['id']}\t{tag}")
PY
)

	rm -rf "$tmp"
}

upload_release() {
	local tag="$1" name="$2" notes="$3"
	shift 3
	local files=("$@")
	local api="https://api.github.com"
	local auth=(
		-H "Authorization: Bearer ${GITHUB_AUTH_TOKEN}"
		-H "Accept: application/vnd.github+json"
		-H "X-GitHub-Api-Version: 2022-11-28"
		-H "User-Agent: local-build-script"
	)
	local tmp
	tmp="$(mktemp -d)"
	local payload="$tmp/release.json"
	local resp="$tmp/resp.json"

	python3 - "$tag" "$name" "$notes" > "$payload" <<'PY'
import json
import sys

tag, name, notes = sys.argv[1], sys.argv[2], sys.argv[3]
body = open(notes, encoding="utf-8").read()
print(json.dumps({
    "tag_name": tag,
    "name": name,
    "body": body,
    "draft": False,
    "prerelease": False,
}, ensure_ascii=False))
PY

	log "检查 GitHub Release: $tag"
	local code release_id
	code="$(curl -sS -o "$resp" -w '%{http_code}' "${auth[@]}" \
		"$api/repos/$GITHUB_REPO/releases/tags/$tag" || true)"

	if [[ "$code" == "200" ]]; then
		release_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["id"])' "$resp")"
		code="$(curl -sS -o "$resp" -w '%{http_code}' -X PATCH "${auth[@]}" \
			-H "Content-Type: application/json" --data-binary @"$payload" \
			"$api/repos/$GITHUB_REPO/releases/$release_id" || true)"
		if [[ "$code" != "200" ]]; then
			cat "$resp" >&2
			die "更新 Release 失败（HTTP $code）"
		fi

		# 固定 tag 下只保留本次构建的附件，先删除旧附件
		local assets="$tmp/assets.json"
		code="$(curl -sS -o "$assets" -w '%{http_code}' "${auth[@]}" \
			"$api/repos/$GITHUB_REPO/releases/$release_id/assets?per_page=100" || true)"
		if [[ "$code" == "200" ]]; then
			while IFS=$'\t' read -r aid aname; do
				[[ -n "$aid" ]] || continue
				log "删除旧附件: $aname"
				local dcode
				dcode="$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE "${auth[@]}" \
					"$api/repos/$GITHUB_REPO/releases/assets/$aid" || true)"
				[[ "$dcode" == "204" ]] || warn "删除附件 $aname 失败（HTTP $dcode）"
			done < <(python3 - "$assets" <<'PY'
import json
import sys

assets = json.load(open(sys.argv[1], encoding="utf-8"))
for a in assets:
    print(f"{a['id']}\t{a['name']}")
PY
)
		fi
	elif [[ "$code" == "404" ]]; then
		code="$(curl -sS -o "$resp" -w '%{http_code}' -X POST "${auth[@]}" \
			-H "Content-Type: application/json" --data-binary @"$payload" \
			"$api/repos/$GITHUB_REPO/releases" || true)"
		if [[ "$code" != "201" ]]; then
			cat "$resp" >&2
			die "创建 Release 失败（HTTP $code）"
		fi
		release_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["id"])' "$resp")"
	else
		cat "$resp" >&2
		die "查询 Release 失败（HTTP $code）"
	fi

	local upload_url html_url
	upload_url="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["upload_url"])' "$resp")"
	html_url="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["html_url"])' "$resp")"
	upload_url="${upload_url%%\{*}"

	local f fname enc_fname ucode
	for f in "${files[@]}"; do
		fname="$(basename -- "$f")"
		enc_fname="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$fname")"
		log "上传附件: $fname"
		ucode="$(curl -sS -o "$resp" -w '%{http_code}' -X POST "${auth[@]}" \
			-H "Content-Type: application/octet-stream" --data-binary @"$f" \
			"$upload_url?name=$enc_fname" || true)"
		if [[ "$ucode" != "201" ]]; then
			cat "$resp" >&2
			die "上传附件 $fname 失败（HTTP $ucode）"
		fi
	done

	rm -rf "$tmp"
	log "Release 已更新: $html_url"
}

build_target() {
	local key="$1"
	local name="${T_NAME[$key]}" base="${T_BASE[$key]}" cfg="${T_CONFIG[$key]}"
	local model="${T_MODEL[$key]}" target_dir="${T_TARGET_DIR[$key]}"
	local image_prefix="${T_IMAGE_PREFIX[$key]}" expect_sysup="${T_SYSUPGRADE[$key]}"
	local initramfs_suffix="${T_INITRAMFS_SUFFIX[$key]}" fttr="${T_FTTR[$key]}"

	log "开始编译 $key（$name / $model，FTTR=$fttr）"
	cd "$ZWRT_DIR"
	: > .config
	[[ -z "$base" ]] || cat "$SCRIPT_DIR/$base" >> .config
	cat "$SCRIPT_DIR/$cfg" >> .config
	sed -i 's/\r$//' .config
	grep -q '^CONFIG_DEVEL=y' .config || printf '\nCONFIG_DEVEL=y\n' >> .config
	grep -q '^CONFIG_CCACHE=y' .config || printf 'CONFIG_CCACHE=y\n' >> .config
	make defconfig

	make download -j"$JOBS"
	find dl -size -1024c -exec rm -f {} \;

	CCACHE_DIR="$ZWRT_DIR/.ccache" ccache -z || true
	make -j"$JOBS" || make -j1 V=s
	echo "===== ccache 命中率统计 ====="
	CCACHE_DIR="$ZWRT_DIR/.ccache" ccache -s || true

	local target_path="$ZWRT_DIR/bin/targets/$target_dir"
	local rev
	rev="$(head -n1 "$target_path/version.buildinfo" 2>/dev/null | tr -d '\r' || true)"
	[[ -n "$rev" ]] || rev="$(cd "$ZWRT_DIR" && bash scripts/getver.sh)"
	[[ "$rev" =~ ^r[0-9]+(\+[0-9]+)?-[0-9a-f]+$ ]] \
		|| die "无法获取有效的固件版本号: ${rev:-empty}"

	local sysupgrade_src initramfs_src manifest_src
	sysupgrade_src="$(find "$target_path" -type f \
		-name "zwrt-*-${model}-squashfs-sysupgrade.bin" -print -quit)"
	initramfs_src="$(find "$target_path" -type f \
		-name "zwrt-*-${model}-${initramfs_suffix}" -print -quit)"
	manifest_src="$(find "$target_path" -type f \
		-name "zwrt-*-${model}.manifest" -print -quit)"
	[[ -n "$initramfs_src" ]] || die "[$key] 未找到 initramfs 镜像"
	if [[ -z "$sysupgrade_src" && "$expect_sysup" == "true" ]]; then
		die "[$key] 未找到 sysupgrade 镜像"
	fi

	local has_sysupgrade=false
	if [[ -n "$sysupgrade_src" ]]; then
		local sysupgrade_out="$RELEASE_DIR/${image_prefix}-${model}-squashfs-sysupgrade-${rev}.bin"
		cp -v "$sysupgrade_src" "$sysupgrade_out"
		RELEASE_FILES+=("$sysupgrade_out")
		has_sysupgrade=true
	fi
	local initramfs_out="$RELEASE_DIR/${image_prefix}-${model}-${initramfs_suffix}"
	local manifest_out="$RELEASE_DIR/packages-${model}.txt"
	cp -v "$initramfs_src" "$initramfs_out"
	RELEASE_FILES+=("$initramfs_out")
	if [[ -n "$manifest_src" ]]; then
		cp -v "$manifest_src" "$manifest_out"
	else
		warn "[$key] 未找到软件包清单，生成空清单"
		: > "$manifest_out"
	fi
	RELEASE_FILES+=("$manifest_out")
	log "固件版本: $rev，产物目录: $RELEASE_DIR"

	generate_release_notes "$key" "$RELEASE_DIR" "$model" "$target_dir" "$image_prefix" \
		"$initramfs_suffix" "$rev" "$has_sysupgrade"
}

# -------------------- 参数解析 --------------------
load_targets

REQ_TARGETS=()
while [[ $# -gt 0 ]]; do
	case "$1" in
		-h|--help)
			usage
			exit 0
			;;
		-j|--jobs)
			[[ $# -ge 2 ]] || die "$1 需要参数"
			JOBS="$2"
			shift 2
			;;
		--no-upload)
			DO_UPLOAD=0
			shift
			;;
		--skip-deps)
			SKIP_DEPS=1
			shift
			;;
		all)
			REQ_TARGETS+=("all")
			shift
			;;
		*)
			if [[ -v T_NAME["$1"] ]]; then
				REQ_TARGETS+=("$1")
				shift
			else
				die "未知参数/机型: $1（使用 --help 查看用法）"
			fi
			;;
	esac
done
[[ "$JOBS" =~ ^[0-9]+$ ]] || die "JOBS 必须是正整数: $JOBS"
[[ ${#REQ_TARGETS[@]} -gt 0 ]] || REQ_TARGETS=(all)

TARGETS=()
add_target() {
	local t="$1" x
	if [[ ${#TARGETS[@]} -gt 0 ]]; then
		for x in "${TARGETS[@]}"; do
			[[ "$x" == "$t" ]] && return 0
		done
	fi
	TARGETS+=("$t")
}
for t in "${REQ_TARGETS[@]}"; do
	if [[ "$t" == "all" ]]; then
		for k in "${TARGET_KEYS[@]}"; do
			add_target "$k"
		done
	else
		add_target "$t"
	fi
done

# -------------------- GitHub 仓库与认证 --------------------
GITHUB_REPO="${GITHUB_REPOSITORY:-$(detect_repo_slug || true)}"
if [[ -n "$GITHUB_REPO" && ! "$GITHUB_REPO" =~ ^[^/]+/[^/]+$ ]]; then
	die "无法识别 GITHUB_REPOSITORY: $GITHUB_REPOSITORY"
fi
if [[ $DO_UPLOAD -eq 1 ]]; then
	[[ -n "$GITHUB_REPO" ]] || die "无法确定 GitHub 仓库，请设置 GITHUB_REPOSITORY=owner/repo"
	GITHUB_AUTH_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
	if [[ -z "$GITHUB_AUTH_TOKEN" ]] && command -v gh >/dev/null 2>&1; then
		GITHUB_AUTH_TOKEN="$(gh auth token 2>/dev/null || true)"
	fi
	[[ -n "$GITHUB_AUTH_TOKEN" ]] \
		|| die "未找到 GitHub Token：请设置 GITHUB_TOKEN / GH_TOKEN，或先执行 gh auth login；仅本地编译可加 --no-upload"
else
	GITHUB_AUTH_TOKEN=""
	GITHUB_REPO="${GITHUB_REPO:-local/unknown}"
fi
CFG_SHA="$(git -C "$SCRIPT_DIR" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)"

# -------------------- 主流程 --------------------
ensure_deps
fetch_upstream
STAMP="$(TZ='Asia/Shanghai' date +'%y%m%d-%H%M')"
BUILD_DATE="$(TZ='Asia/Shanghai' date +'%Y%m%d')"
RELEASE_TAG="${RELEASE_TAG_PREFIX}-${BUILD_DATE}"
prepare_overlay_and_feeds
mkdir -p "$RELEASE_DIR" "$NOTES_DIR"

for target in "${TARGETS[@]}"; do
	build_target "$target"
done

combine_release_notes

if [[ $DO_UPLOAD -eq 1 ]]; then
	cleanup_old_releases
	upload_release "$RELEASE_TAG" "ZWRT-BUILD-${BUILD_DATE}" \
		"$RELEASE_DIR/release-notes.md" "${RELEASE_FILES[@]}"
else
	log "已跳过 Release 上传（--no-upload）"
fi

log "全部完成（targets: ${#TARGETS[@]}，Release tag: ${RELEASE_TAG}）"
