#!/usr/bin/env bash
# Install or update the latest stable GOST release from the official GitHub repo.
set -Eeuo pipefail
umask 022

readonly REPO="go-gost/gost"
readonly LATEST_URL="https://github.com/${REPO}/releases/latest"
INSTALL_DIR="${GOST_INSTALL_DIR:-/usr/local/bin}"
TMP_DIR=""
NEW_BIN=""

log() { printf '[gost-installer] %s\n' "$*"; }
die() { printf '[gost-installer] ERROR: %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [[ -n "${NEW_BIN}" ]]; then
    rm -f -- "${NEW_BIN}"
  fi
  if [[ -n "${TMP_DIR}" ]]; then
    rm -rf -- "${TMP_DIR}"
  fi
}
trap cleanup EXIT

[[ "${EUID}" -eq 0 ]] || die "需要 root 权限。请用 sudo bash install-gost.sh 运行。"
[[ "$(uname -s)" == "Linux" ]] || die "此脚本仅支持 Linux。"
[[ "${INSTALL_DIR}" == /* ]] || die "GOST_INSTALL_DIR 必须是绝对路径。"

# Ubuntu minimal images may not include curl. Install only the small set of
# missing prerequisites when running on Ubuntu; do not alter other distros.
required_commands=(curl python3 tar sha256sum install)
missing=()
for cmd in "${required_commands[@]}"; do
  command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
done
if ((${#missing[@]})); then
  if command -v apt-get >/dev/null 2>&1 && [[ -r /etc/os-release ]] && grep -q '^ID=ubuntu$' /etc/os-release; then
    log "安装缺少的系统依赖：${missing[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl python3 tar coreutils
  else
    die "缺少命令：${missing[*]}。请先安装这些依赖后重试。"
  fi
fi

case "$(uname -m)" in
  x86_64|amd64) arch="amd64" ;;
  aarch64|arm64) arch="arm64" ;;
  armv7l|armv7*) arch="armv7" ;;
  armv6l|armv6*) arch="armv6" ;;
  armv5*) arch="armv5" ;;
  i386|i486|i586|i686) arch="386" ;;
  riscv64) arch="riscv64" ;;
  *) die "不支持的 CPU 架构：$(uname -m)" ;;
esac

TMP_DIR="$(mktemp -d)"
log "通过 GitHub 官方 latest 重定向查询最新稳定版本（架构：${arch}）"
latest_release_url="$(curl --fail --silent --show-error --location --retry 3 \
  --connect-timeout 15 --max-time 60 --proto '=https' --proto-redir '=https' \
  --output /dev/null --write-out '%{url_effective}' "${LATEST_URL}")" \
  || die "无法查询 GitHub 最新发布；请检查网络后重试。"

if [[ "${latest_release_url}" =~ ^https://github\.com/${REPO}/releases/tag/(v?[0-9][0-9A-Za-z.+-]*)$ ]]; then
  tag="${BASH_REMATCH[1]}"
else
  die "GitHub 返回了无法识别的 latest 发布地址：${latest_release_url}"
fi
version="${tag#v}"
asset_name="gost_${version}_linux_${arch}.tar.gz"
archive_url="https://github.com/${REPO}/releases/download/${tag}/${asset_name}"
checksums_url="https://github.com/${REPO}/releases/download/${tag}/checksums.txt"
archive="${TMP_DIR}/${asset_name}"
checksums_file="${TMP_DIR}/checksums.txt"

log "下载 GOST ${tag}"
curl --fail --silent --show-error --location --retry 3 \
  --connect-timeout 15 --max-time 300 --proto '=https' --proto-redir '=https' \
  "${archive_url}" -o "${archive}" \
  || die "下载 ${asset_name} 失败；请确认该版本提供此 CPU 架构的包。"
curl --fail --silent --show-error --location --retry 3 \
  --connect-timeout 15 --max-time 60 --proto '=https' --proto-redir '=https' \
  "${checksums_url}" -o "${checksums_file}" \
  || die "下载官方 checksums.txt 失败。"

expected_sha256="$(python3 - "${checksums_file}" "${asset_name}" <<'PY'
import re
import sys

path, wanted = sys.argv[1:]
matches = []
with open(path, encoding="utf-8") as f:
    for line in f:
        fields = line.strip().split()
        if len(fields) >= 2 and fields[-1].lstrip("*") == wanted:
            matches.append(fields[0])
if len(matches) != 1 or not re.fullmatch(r"[0-9a-fA-F]{64}", matches[0]):
    raise SystemExit(f"checksums.txt 中没有唯一、有效的 {wanted} SHA-256 值")
print(matches[0].lower())
PY
)" || die "读取官方 SHA-256 校验值失败。"
actual_sha256="$(sha256sum "${archive}")"
actual_sha256="${actual_sha256%% *}"
[[ "${actual_sha256}" == "${expected_sha256}" ]] || die "SHA-256 校验失败；未更改现有安装。"
log "SHA-256 校验通过"

# Extract only the expected binary and stage it next to the destination so the
# final rename is atomic and an existing installation is preserved on failure.
tar -xzf "${archive}" -C "${TMP_DIR}" --no-same-owner --no-same-permissions gost
[[ -f "${TMP_DIR}/gost" && ! -L "${TMP_DIR}/gost" ]] || die "发布包中未找到有效的 gost 可执行文件。"
chmod 0755 "${TMP_DIR}/gost"
install -d -m 0755 "${INSTALL_DIR}"
NEW_BIN="${INSTALL_DIR}/.gost.new.$$"
install -o root -g root -m 0755 "${TMP_DIR}/gost" "${NEW_BIN}"
mv -f -- "${NEW_BIN}" "${INSTALL_DIR}/gost"
NEW_BIN=""

log "安装完成：GOST ${tag} → ${INSTALL_DIR}/gost"
log "可用 gost -h 查看帮助。若已有 GOST 服务正在运行，请重启该服务以加载新版本。"
