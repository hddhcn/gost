#!/usr/bin/env bash
# GOST v3 最新稳定版一键安装脚本
# 适用: Ubuntu 20.04 / 22.04 / 24.04 / 26.04，x86_64(AMD64) / ARM64 云服务器
#
# 用法:
#   sudo bash install-gost.sh                 # 安装最新稳定版 v3
#   sudo bash install-gost.sh --version v3.3.3
#   bash install-gost.sh --dry-run            # 只解析版本/校验和并打印计划，不安装
#   sudo bash install-gost.sh --force         # 非受支持 Ubuntu 版本也继续
#
# 环境变量:
#   GOST_VERSION=v3.3.3   指定版本（同 --version）
#   GOST_CPU_V3=1         x86_64 时使用 amd64v3 构建（需 CPU 支持 AVX2 等 x86-64-v3）
#   GITHUB_TOKEN=...      可选，GitHub API 限流时使用
#
# 说明:
#   - 从官方仓库 go-gost/gost 的 GitHub Releases 获取最新稳定版（排除 nightly/预发布）。
#   - 下载后强制用官方 checksums.txt 做 SHA-256 校验，校验失败不安装。
#   - 二进制安装到 /usr/bin/gost；若已有 gost systemd 服务在运行，安装后自动重启，
#     重启失败则回滚到旧二进制。
#   - 本脚本只安装程序，不生成代理配置、不开放防火墙端口。

set -Eeuo pipefail

REPO="go-gost/gost"
API_LATEST="https://api.github.com/repos/${REPO}/releases/latest"
DOWNLOAD_BASE="https://github.com/${REPO}/releases/download"
INSTALL_PATH="/usr/bin/gost"
CONFIG_DIR="/etc/gost"

VERSION="${GOST_VERSION:-}"
DRY_RUN=0
FORCE=0
ORIGINAL_ARGS=("$@")

usage() {
  cat <<'EOF'
用法: install-gost.sh [选项]

  --version <vX.Y.Z>  安装指定 v3 稳定版（默认最新稳定版）
  --dry-run           只解析版本并打印安装计划，不实际安装
  --force             系统不在 Ubuntu 20.04/22.04/24.04/26.04 列表时仍继续
  -h, --help          显示帮助

环境变量: GOST_VERSION, GOST_CPU_V3=1, GITHUB_TOKEN
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || { echo "错误: --version 需要版本号" >&2; exit 2; }
      VERSION="$2"; shift 2 ;;
    --version=*) VERSION="${1#*=}"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "错误: 未知参数 $1" >&2; usage >&2; exit 2 ;;
  esac
done

log()  { printf '\033[32m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------- 系统与架构检查 ----------
check_ubuntu() {
  local id="" ver=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    id="$(. /etc/os-release && echo "${ID:-}")"
    ver="$(. /etc/os-release && echo "${VERSION_ID:-}")"
  fi
  case "${id}:${ver}" in
    ubuntu:20.04|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04)
      log "系统: Ubuntu ${ver}" ;;
    *)
      if [[ "${FORCE}" -eq 1 ]]; then
        warn "系统 ${id:-未知} ${ver:-未知} 不在受支持列表（Ubuntu 20.04/22.04/24.04/26.04），因 --force 继续"
      else
        die "仅支持 Ubuntu 20.04 / 22.04 / 24.04 / 26.04，当前为 ${id:-未知} ${ver:-未知}；确认要继续请加 --force"
      fi ;;
  esac
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)
      if [[ "${GOST_CPU_V3:-0}" == "1" ]]; then
        grep -qw avx2 /proc/cpuinfo 2>/dev/null || die "GOST_CPU_V3=1 但 CPU 未检测到 AVX2，请去掉该变量使用 amd64 构建"
        echo "amd64v3"
      else
        echo "amd64"
      fi ;;
    aarch64|arm64) echo "arm64" ;;
    *) die "不支持的架构: $(uname -m)（仅支持 x86_64/AMD64 与 ARM64）" ;;
  esac
}

# ---------- 权限与依赖 ----------
ensure_root() {
  [[ "${DRY_RUN}" -eq 1 ]] && return 0
  if [[ "$(id -u)" -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1; then
      log "需要 root 权限，使用 sudo 重新执行..."
      exec sudo -E bash "$0" "${ORIGINAL_ARGS[@]}"
    fi
    die "请用 root 运行: sudo bash $0"
  fi
}

ensure_deps() {
  local missing=()
  command -v curl >/dev/null 2>&1 || missing+=(curl)
  command -v tar >/dev/null 2>&1 || missing+=(tar)
  command -v gzip >/dev/null 2>&1 || missing+=(gzip)
  command -v sha256sum >/dev/null 2>&1 || missing+=(coreutils)
  [[ -e /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)
  if [[ ${#missing[@]} -gt 0 ]]; then
    [[ "${DRY_RUN}" -eq 1 ]] && die "缺少依赖: ${missing[*]}（dry-run 不自动安装，请先 apt-get install -y ${missing[*]}）"
    log "安装依赖: ${missing[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq "${missing[@]}"
  fi
}

# ---------- 版本解析 ----------
curl_github() {
  local args=(-fsSL --retry 3 --connect-timeout 10 -H "Accept: application/vnd.github+json")
  [[ -n "${GITHUB_TOKEN:-}" ]] && args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  curl "${args[@]}" "$@"
}

resolve_version() {
  if [[ -n "${VERSION}" ]]; then
    VERSION="${VERSION#v}"
    [[ "${VERSION}" =~ ^3\.[0-9]+\.[0-9]+$ ]] || die "版本号必须是 v3 稳定版格式，如 v3.3.3（当前: ${VERSION}）"
    echo "${VERSION}"
    return 0
  fi
  # /releases/latest 返回最新非草稿、非预发布版本，自动排除 nightly。
  # 先走 github.com 的重定向解析版本号，不占 api.github.com 未认证限额
  # （共享出口 IP 上 API 很容易 403 限流）；重定向解析失败再回退 API。
  local headers location tag json
  headers="$(curl -fsSI --retry 3 --connect-timeout 10 \
    "https://github.com/${REPO}/releases/latest" 2>/dev/null || true)"
  location="$(printf '%s\n' "${headers}" | tr -d '\r' \
    | awk 'tolower($1) == "location:" { print $2; exit }')"
  case "${location}" in
    */releases/tag/*) tag="${location##*/releases/tag/}" ;;
    *) tag="" ;;
  esac
  if [[ -z "${tag}" ]]; then
    json="$(curl_github "${API_LATEST}")" \
      || die "无法获取最新版本（github.com 重定向与 GitHub API 均失败，API 可能限流；检查网络、设置 GITHUB_TOKEN，或用 --version 指定版本）"
    tag="$(printf '%s' "${json}" \
      | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
      | awk 'NR == 1 { print; exit }')"
    [[ -n "${tag}" ]] || die "未能解析最新版本号"
  fi
  tag="${tag#v}"
  [[ "${tag}" =~ ^3\.[0-9]+\.[0-9]+$ ]] || die "最新稳定版为 v${tag}，不是 v3；如需指定 v3 版本请用 --version v3.x.y"
  echo "${tag}"
}

# ---------- 主流程 ----------
main() {
  check_ubuntu
  local arch; arch="$(detect_arch)"
  log "架构: $(uname -m) -> ${arch}"

  ensure_root
  ensure_deps

  local version; version="$(resolve_version)"
  local asset="gost_${version}_linux_${arch}.tar.gz"
  local url="${DOWNLOAD_BASE}/v${version}/${asset}"
  local sums_url="${DOWNLOAD_BASE}/v${version}/checksums.txt"
  log "目标版本: GOST v${version}"
  log "下载地址: ${url}"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    local expected
    expected="$(curl_github "${sums_url}" | awk -v f="${asset}" '{n=$2; sub(/^\*/,"",n); if(n==f){print $1; exit}}')" \
      || die "无法获取官方 checksums.txt"
    [[ -n "${expected}" ]] || die "checksums.txt 中没有 ${asset} 的校验和"
    echo "dry-run 计划:"
    echo "  版本:     v${version}"
    echo "  架构包:   ${asset}"
    echo "  SHA-256:  ${expected}"
    echo "  安装路径: ${INSTALL_PATH}"
    echo "未做任何修改。"
    return 0
  fi

  TMPDIR_GOST="$(mktemp -d)"
  trap 'rm -rf "${TMPDIR_GOST}"' EXIT
  local tmpdir="${TMPDIR_GOST}"

  log "下载 ${asset} ..."
  curl_github -o "${tmpdir}/${asset}" "${url}" || die "下载失败: ${url}"
  curl_github -o "${tmpdir}/checksums.txt" "${sums_url}" || die "下载 checksums.txt 失败"

  local expected actual
  expected="$(awk -v f="${asset}" '{n=$2; sub(/^\*/,"",n); if(n==f){print $1; exit}}' "${tmpdir}/checksums.txt")"
  [[ -n "${expected}" ]] || die "checksums.txt 中没有 ${asset} 的校验和，停止安装"
  actual="$(sha256sum "${tmpdir}/${asset}" | awk '{print $1}')"
  [[ "${actual}" == "${expected}" ]] || die "SHA-256 校验失败（期望 ${expected}，实际 ${actual}），停止安装"
  log "SHA-256 校验通过"

  tar -xzf "${tmpdir}/${asset}" -C "${tmpdir}" gost || die "解压失败"
  [[ -x "${tmpdir}/gost" ]] || chmod +x "${tmpdir}/gost"

  # 安装前先验证新二进制能运行且版本匹配
  local new_ver
  new_ver="$("${tmpdir}/gost" -V 2>&1)" || die "下载的 gost 二进制无法运行"
  new_ver="${new_ver%%$'\n'*}"
  case "${new_ver}" in
    "gost ${version}"*) log "二进制版本确认: ${new_ver}" ;;
    *) die "二进制版本不匹配（期望 gost ${version}，实际: ${new_ver}）" ;;
  esac

  # 备份旧版并原子替换
  local backup=""
  if [[ -x "${INSTALL_PATH}" ]]; then
    backup="${INSTALL_PATH}.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "${INSTALL_PATH}" "${backup}"
    log "已备份旧版到 ${backup}"
  fi
  install -m 0755 "${tmpdir}/gost" "${INSTALL_PATH}.tmp.$$"
  mv -f "${INSTALL_PATH}.tmp.$$" "${INSTALL_PATH}"
  mkdir -p "${CONFIG_DIR}"

  # 若 gost 服务正在运行则重启，失败回滚
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet gost 2>/dev/null; then
    log "检测到 gost 服务运行中，重启服务..."
    if ! systemctl restart gost; then
      warn "gost 服务重启失败"
      if [[ -n "${backup}" ]]; then
        warn "回滚到旧版二进制 ${backup}"
        install -m 0755 "${backup}" "${INSTALL_PATH}"
        systemctl restart gost || true
      fi
      die "服务重启失败，已尝试回滚，请检查: systemctl status gost; journalctl -u gost -n 50"
    fi
    log "gost 服务已重启"
  fi

  local installed_ver
  installed_ver="$("${INSTALL_PATH}" -V 2>&1)"
  log "安装完成: ${installed_ver%%$'\n'*} → ${INSTALL_PATH}/gost"
  if [[ -x /usr/local/bin/gost ]]; then
    warn "检测到旧路径 /usr/local/bin/gost 仍存在，PATH 可能优先调用它；确认不需要后可删除: rm -f /usr/local/bin/gost"
  fi
  echo
  echo "验证:  gost -V"
  echo "配置目录: ${CONFIG_DIR}（本脚本未生成代理配置，未开放防火墙端口）"
  echo "快速测试示例（HTTP 代理监听 8080）:  gost -L 'http://:8080'"
}

main "$@"
