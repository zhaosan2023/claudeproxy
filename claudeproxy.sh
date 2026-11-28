#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 改为 VPS 公网 IPv4 或 DNS 域名；不带协议、端口或路径。
SERVER_HOST="151.115.170.100"

REALITY_CANDIDATES=(
  "www.microsoft.com"
  "www.cloudflare.com"
  "www.apple.com"
  "www.google.com"
  "www.bing.com"
)

# 在 UDP 20000-50000 中选取一段连续且当前没有本机 UDP socket 占用的范围。
HOP_WIDTH=1000

BASE="/var/lib/racknerd-proxy"
CONFIG_DIR="/etc/sing-box-racknerd"
INSTALL_DIR="/opt/sing-box-racknerd"
SERVICE_FILE="/etc/systemd/system/sing-box-racknerd.service"
HOP_SERVICE_FILE="/etc/systemd/system/sing-box-racknerd-hy2-hop.service"
HOP_HELPER="/usr/local/sbin/apply-racknerd-hy2-hop"
SERVICE_DROPIN_DIR="/etc/systemd/system/sing-box-racknerd.service.d"
SERVICE_DROPIN_FILE="${SERVICE_DROPIN_DIR}/override.conf"
BBR_FILE="/etc/sysctl.d/99-racknerd-bbr.conf"
NFT_TABLE="racknerd_hy2_hop"
QR_DIR="/root/racknerd-proxy-qr"
INFO_FILE="/root/racknerd-proxy-info.txt"

die() {
  printf '错误：%s\n' "$*" >&2
  exit 1
}

require_root() {
  [[ "$EUID" -eq 0 ]] || die "请以 root 运行。"
}

uninstall() {
  require_root

  if [[ ! -f "$BASE/managed-by-claudeproxy" ]]; then
    echo "未找到本脚本的安装标记；没有删除任何文件或服务。"
    exit 0
  fi

  echo "停止并移除本脚本专属服务……"
  systemctl disable --now sing-box-racknerd.service 2>/dev/null || true
  systemctl disable --now sing-box-racknerd-hy2-hop.service 2>/dev/null || true

  # systemctl disable 通常会移除此类链接；这里再清理本脚本的精确路径。
  rm -f \
    /etc/systemd/system/multi-user.target.wants/sing-box-racknerd.service \
    /etc/systemd/system/multi-user.target.wants/sing-box-racknerd-hy2-hop.service

  if command -v nft >/dev/null 2>&1; then
    nft delete table ip "$NFT_TABLE" 2>/dev/null || true
  fi

  # 清理先前手动修复时创建的 override，但只删内容完全匹配的文件。
  if [[ -f "$SERVICE_DROPIN_FILE" ]]; then
    expected_override=$'[Service]\nRestrictAddressFamilies=\nRestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK'
    if [[ "$(<"$SERVICE_DROPIN_FILE")" == "$expected_override" ]]; then
      rm -f "$SERVICE_DROPIN_FILE"
    else
      echo "提示：systemd override 内容与预期不同，保留未删除：$SERVICE_DROPIN_FILE"
    fi
  fi
  rmdir "$SERVICE_DROPIN_DIR" 2>/dev/null || true

  rm -f "$SERVICE_FILE" "$HOP_SERVICE_FILE" "$HOP_HELPER"
  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed \
    sing-box-racknerd.service \
    sing-box-racknerd-hy2-hop.service 2>/dev/null || true

  # 仅当当前值仍为本脚本设置值时恢复，避免覆盖后续手动更改。
  if [[ -r "$BASE/original_tcp_cc" ]]; then
    current="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
    if [[ "$current" == "bbr" ]]; then
      original="$(<"$BASE/original_tcp_cc")"
      [[ -z "$original" ]] ||
        sysctl -w "net.ipv4.tcp_congestion_control=$original" >/dev/null
    else
      echo "提示：拥塞控制当前不是 bbr，未覆盖当前值。"
    fi
  fi

  if [[ -r "$BASE/original_qdisc" ]]; then
    current="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"
    if [[ "$current" == "fq" ]]; then
      original="$(<"$BASE/original_qdisc")"
      [[ -z "$original" ]] || sysctl -w "net.core.default_qdisc=$original" >/dev/null
    else
      echo "提示：默认 qdisc 当前不是 fq，未覆盖当前值。"
    fi
  fi

  expected_bbr=$'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr'
  if [[ -f "$BBR_FILE" ]] && [[ "$(<"$BBR_FILE")" == "$expected_bbr" ]]; then
    rm -f "$BBR_FILE"
  else
    echo "提示：BBR 配置文件不存在或内容已变化，未删除它。"
  fi

  # 如果运行脚本前 NTP 为关闭状态，并且现在仍为开启状态，则恢复关闭。
  if [[ -r "$BASE/original_ntp" ]]; then
    original_ntp="$(<"$BASE/original_ntp")"
    current_ntp="$(timedatectl show -p NTP --value 2>/dev/null || true)"
    if [[ "$original_ntp" == "no" && "$current_ntp" == "yes" ]]; then
      timedatectl set-ntp false 2>/dev/null || true
    fi
  fi

  if id sing-box-racknerd >/dev/null 2>&1; then
    userdel sing-box-racknerd 2>/dev/null || true
  fi
  if getent group sing-box-racknerd >/dev/null 2>&1; then
    groupdel sing-box-racknerd 2>/dev/null || true
  fi

  rm -rf "$CONFIG_DIR" "$INSTALL_DIR" "$QR_DIR"
  rm -f "$INFO_FILE"
  rm -rf "$BASE"

  echo "已清理本脚本创建的配置、二进制、服务、端口跳跃规则、二维码和信息文件。"
  echo "系统依赖包、手动防火墙规则和云安全组规则未更改。"
}

# 关键修复：卸载执行后立即退出，绝不落入下面的安装流程。
if [[ "${1:-}" == "uninstall" ]]; then
  uninstall
  exit 0
fi

[[ $# -eq 0 ]] || die "用法：$0 [uninstall]"
require_root

[[ -r /etc/os-release ]] || die "找不到 /etc/os-release。"
. /etc/os-release
[[ "${ID:-}" == "debian" || "${ID_LIKE:-}" == *debian* ]] ||
  die "本脚本仅支持 Debian/Ubuntu 系统。"
command -v systemctl >/dev/null || die "未检测到 systemd。"
command -v python3 >/dev/null || die "需要 python3。"
command -v apt-get >/dev/null || die "需要 apt-get。"

[[ "$SERVER_HOST" != "REPLACE_WITH_SERVER_IPV4_OR_DOMAIN" ]] ||
  die "请先修改脚本中的 SERVER_HOST。"

python3 - "$SERVER_HOST" <<'PY'
import ipaddress
import re
import sys

host = sys.argv[1]
try:
    ipaddress.IPv4Address(host)
except ValueError:
    if (
        len(host) > 253
        or not host
        or any(
            not re.fullmatch(
                r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?",
                label
            )
            for label in host.rstrip(".").split(".")
        )
    ):
        raise SystemExit(
            "SERVER_HOST 必须是 IPv4 地址或普通 DNS 域名；本脚本不支持 IPv6。"
        )
PY

# 不覆盖同名资源或已有节点。
[[ ! -e "$BASE" ]] || die "$BASE 已存在；请先检查或执行本脚本 uninstall。"
[[ ! -e "$CONFIG_DIR" ]] || die "$CONFIG_DIR 已存在；不会覆盖。"
[[ ! -e "$INSTALL_DIR" ]] || die "$INSTALL_DIR 已存在；不会覆盖。"
[[ ! -e "$SERVICE_FILE" ]] || die "RackNerd systemd 服务已存在；不会覆盖。"
[[ ! -e "$HOP_SERVICE_FILE" ]] || die "端口跳跃 systemd 服务已存在；不会覆盖。"
[[ ! -e "$HOP_HELPER" ]] || die "端口跳跃 helper 已存在；不会覆盖。"
[[ ! -e "$BBR_FILE" ]] || die "BBR 配置文件已存在；不会覆盖。"
[[ ! -e "$QR_DIR" ]] || die "$QR_DIR 已存在；不会覆盖。"
[[ ! -e "$INFO_FILE" ]] || die "$INFO_FILE 已存在；请先备份或改名。"
[[ ! -e "$SERVICE_DROPIN_FILE" ]] || die "systemd override 已存在；不会覆盖。"
! id sing-box-racknerd >/dev/null 2>&1 ||
  die "用户 sing-box-racknerd 已存在；停止以避免误用。"
! getent group sing-box-racknerd >/dev/null 2>&1 ||
  die "用户组 sing-box-racknerd 已存在；停止以避免误用。"

[[ "$HOP_WIDTH" =~ ^[0-9]+$ ]] || die "HOP_WIDTH 必须是整数。"
(( HOP_WIDTH >= 100 && HOP_WIDTH <= 10000 )) ||
  die "HOP_WIDTH 必须在 100 到 10000 之间。"

choose_listener_port() {
  local proto="$1"
  local preferred="$2"

  python3 - "$proto" "$preferred" <<'PY'
import errno
import secrets
import socket
import sys

proto = sys.argv[1]
preferred = int(sys.argv[2])
kind = socket.SOCK_STREAM if proto == "tcp" else socket.SOCK_DGRAM

def available(port):
    for family, address in (
        (socket.AF_INET, ("0.0.0.0", port)),
        (socket.AF_INET6, ("::", port, 0, 0)),
    ):
        try:
            sock = socket.socket(family, kind)
        except OSError as exc:
            if family == socket.AF_INET6 and exc.errno in (
                errno.EAFNOSUPPORT, errno.EPROTONOSUPPORT
            ):
                continue
            return False

        try:
            if family == socket.AF_INET6:
                sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            sock.bind(address)
        except OSError as exc:
            if family == socket.AF_INET6 and exc.errno in (
                errno.EAFNOSUPPORT, errno.EPROTONOSUPPORT,
                errno.EADDRNOTAVAIL
            ):
                continue
            return False
        finally:
            sock.close()

    return True

if available(preferred):
    print(preferred)
    raise SystemExit(0)

print(f"{proto.upper()} {preferred} 已占用，将随机选择高端口。", file=sys.stderr)

ports = list(range(49152, 65536))
secrets.SystemRandom().shuffle(ports)
for port in ports:
    if available(port):
        print(port)
        raise SystemExit(0)

raise SystemExit(f"找不到可用的 {proto.upper()} 高端口。")
PY
}

echo "== 检查 TCP/UDP 443 并选择监听端口 =="
REALITY_PORT="$(choose_listener_port tcp 443)" ||
  die "无法选择 Reality TCP 端口。"
HY2_PORT="$(choose_listener_port udp 443)" ||
  die "无法选择 Hysteria2 UDP 端口。"
echo "Reality TCP 端口：$REALITY_PORT"
echo "Hysteria2 UDP 端口：$HY2_PORT"

echo "== 在 UDP 20000-50000 中寻找空闲连续端口范围 =="
HOP_RANGE="$(
  python3 - "$HOP_WIDTH" <<'PY'
import pathlib
import secrets
import sys

width = int(sys.argv[1])
occupied = set()

for path in ("/proc/net/udp", "/proc/net/udp6"):
    try:
        lines = pathlib.Path(path).read_text().splitlines()[1:]
    except OSError:
        continue

    for line in lines:
        fields = line.split()
        if len(fields) < 2:
            continue
        try:
            port = int(fields[1].rsplit(":", 1)[1], 16)
        except (ValueError, IndexError):
            continue
        if 20000 <= port <= 50000:
            occupied.add(port)

free_intervals = []
cursor = 20000
last_start = 50000 - width + 1

for port in sorted(occupied):
    if port < cursor:
        continue
    if port - cursor >= width:
        free_intervals.append((cursor, port - width))
    cursor = port + 1

if last_start >= cursor:
    free_intervals.append((cursor, last_start))

valid = [(a, b) for a, b in free_intervals if a <= b]
if not valid:
    raise SystemExit(
        f"找不到长度为 {width} 的空闲连续范围；"
        f"检测到范围内 UDP socket 数：{len(occupied)}"
    )

low, high = secrets.choice(valid)
start = secrets.randbelow(high - low + 1) + low
print(start, start + width - 1)
PY
)" || die "无法选择端口跳跃范围；尚未安装代理服务。"

read -r HOP_START HOP_END <<<"$HOP_RANGE"
[[ "$HOP_START" =~ ^[0-9]+$ && "$HOP_END" =~ ^[0-9]+$ ]] ||
  die "端口跳跃范围解析失败。"
echo "端口跳跃范围：UDP ${HOP_START}-${HOP_END} -> UDP ${HY2_PORT}"

echo "== 测试 Reality 候选域名的 TLS 1.3 握手 =="
BEST_DOMAIN=""
BEST_SECONDS=""

for domain in "${REALITY_CANDIDATES[@]}"; do
  result="$(
    python3 - "$domain" <<'PY'
import socket
import ssl
import statistics
import sys
import time

host = sys.argv[1]
context = ssl.create_default_context()
context.minimum_version = ssl.TLSVersion.TLSv1_3
context.maximum_version = ssl.TLSVersion.TLSv1_3
samples = []

for _ in range(3):
    try:
        start = time.perf_counter()
        with socket.create_connection((host, 443), timeout=5) as raw:
            with context.wrap_socket(raw, server_hostname=host) as tls:
                if tls.version() == "TLSv1.3":
                    samples.append(time.perf_counter() - start)
    except Exception:
        pass

if len(samples) < 2:
    raise SystemExit(1)

print(f"{statistics.median(samples):.6f} {len(samples)}")
PY
  )" && {
    read -r score successes <<<"$result"
    printf '  %-24s TLS 1.3 握手中位数 %s 秒，成功 %s/3 次\n' \
      "$domain" "$score" "$successes"

    if [[ -z "$BEST_SECONDS" ]] ||
       awk -v a="$score" -v b="$BEST_SECONDS" 'BEGIN {exit !(a < b)}'; then
      BEST_DOMAIN="$domain"
      BEST_SECONDS="$score"
    fi
  } || {
    printf '  %-24s TLS 1.3 验证成功次数不足\n' "$domain"
  }
done

[[ -n "$BEST_DOMAIN" ]] || die "候选域名未通过 TLS 1.3 实测；停止部署。"
echo "选用 Reality 域名：$BEST_DOMAIN"

echo "== 检查并安装必要工具（不安装 nginx）=="
MISSING_PACKAGES=()
command -v curl >/dev/null 2>&1 || MISSING_PACKAGES+=(curl)
command -v openssl >/dev/null 2>&1 || MISSING_PACKAGES+=(openssl)
command -v nft >/dev/null 2>&1 || MISSING_PACKAGES+=(nftables)
command -v qrencode >/dev/null 2>&1 || MISSING_PACKAGES+=(qrencode)

if ((${#MISSING_PACKAGES[@]})); then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends "${MISSING_PACKAGES[@]}"
fi

command -v curl >/dev/null 2>&1 || die "缺少 curl。"
command -v openssl >/dev/null 2>&1 || die "缺少 openssl。"
command -v nft >/dev/null 2>&1 || die "缺少 nft。"
command -v qrencode >/dev/null 2>&1 || die "缺少 qrencode。"

if nft list table ip "$NFT_TABLE" >/dev/null 2>&1; then
  die "nftables 表 ip $NFT_TABLE 已存在；不会覆盖。"
fi

# 建立卸载标记，并记录 BBR/NTP 原值。
mkdir -p "$BASE"
chmod 0700 "$BASE"
touch "$BASE/managed-by-claudeproxy"
chmod 0600 "$BASE/managed-by-claudeproxy"

sysctl -n net.ipv4.tcp_congestion_control >"$BASE/original_tcp_cc"
sysctl -n net.core.default_qdisc >"$BASE/original_qdisc"
timedatectl show -p NTP --value 2>/dev/null >"$BASE/original_ntp" || true
chmod 0600 "$BASE"/original_* 2>/dev/null || true

echo "== 开启时间同步 =="
timedatectl set-ntp true 2>/dev/null || true
for _ in $(seq 1 30); do
  [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)" == "yes" ]] &&
    break
  sleep 1
done
NTP_SYNCED="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
echo "NTPSynchronized=${NTP_SYNCED:-unknown}"
if [[ "$NTP_SYNCED" != "yes" ]]; then
  echo "警告：尚未确认时间同步成功；稍后可用 timedatectl status 检查。" >&2
fi

echo "== 开启 BBR =="
modprobe tcp_bbr 2>/dev/null || true
AVAILABLE_CC="$(sysctl -n net.ipv4.tcp_available_congestion_control)"
grep -qw bbr <<<"$AVAILABLE_CC" ||
  die "当前内核不支持 BBR；没有启动代理服务。可用算法：$AVAILABLE_CC"

cat >"$BBR_FILE" <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
chmod 0644 "$BBR_FILE"
sysctl -w net.core.default_qdisc=fq >/dev/null
sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null
[[ "$(sysctl -n net.ipv4.tcp_congestion_control)" == "bbr" ]] ||
  die "BBR 未能生效。"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "== 获取 sing-box 官方最新版 =="
curl -fsSL \
  -H 'Accept: application/vnd.github+json' \
  -H 'User-Agent: claudeproxy-sing-box-installer' \
  https://api.github.com/repos/SagerNet/sing-box/releases/latest \
  -o "$TMP_DIR/release.json"

case "$(uname -m)" in
  x86_64) SB_ARCH="amd64" ;;
  aarch64|arm64) SB_ARCH="arm64" ;;
  *) die "仅支持 x86_64 和 aarch64；当前架构为 $(uname -m)。" ;;
esac

python3 - "$TMP_DIR/release.json" "$SB_ARCH" "$TMP_DIR/asset-info.json" <<'PY'
import json
import pathlib
import re
import sys

release_path, arch, output_path = sys.argv[1:]
release = json.loads(pathlib.Path(release_path).read_text())
version = release.get("tag_name", "").removeprefix("v")
if not version:
    raise SystemExit("GitHub release JSON 缺少 tag_name。")

archive_name = f"sing-box-{version}-linux-{arch}.tar.gz"
assets = release.get("assets", [])
archive = next((a for a in assets if a.get("name") == archive_name), None)

if archive is None:
    names = "\n".join(f"  {a.get('name', '?')}" for a in assets)
    raise SystemExit(
        f"release 中没有 {archive_name}。\nrelease 附件：\n{names or '  （无）'}"
    )

digest = archive.get("digest") or ""
if not re.fullmatch(r"sha256:[0-9a-fA-F]{64}", digest):
    digest = ""

candidates = []
for asset in assets:
    name = asset.get("name", "")
    if name == archive_name:
        continue
    if re.search(r"(sha.?256|checksum|checksums|sums|hashes)", name, re.I):
        candidates.append({
            "name": name,
            "url": asset.get("browser_download_url", "")
        })

candidates.sort(key=lambda x: len(x["name"]))

pathlib.Path(output_path).write_text(json.dumps({
    "version": version,
    "archive_name": archive_name,
    "archive_url": archive.get("browser_download_url", ""),
    "archive_digest": digest,
    "checksum_candidates": candidates,
    "asset_names": [a.get("name", "?") for a in assets],
}))
PY

json_value() {
  python3 - "$TMP_DIR/asset-info.json" "$1" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1]))
value = data
for key in sys.argv[2].split("."):
    value = value[key]
print(value if value is not None else "")
PY
}

SB_VERSION="$(json_value version)"
SB_ARCHIVE="$(json_value archive_name)"
SB_ARCHIVE_URL="$(json_value archive_url)"
SB_ARCHIVE_DIGEST="$(json_value archive_digest)"
[[ -n "$SB_VERSION" && -n "$SB_ARCHIVE_URL" ]] ||
  die "无法读取官方 release 资产信息。"

echo "官方最新版：$SB_VERSION"
curl -fsSL "$SB_ARCHIVE_URL" -o "$TMP_DIR/$SB_ARCHIVE"

VERIFY_OK=no

# 优先验证 GitHub Release API 提供的 asset digest。
if [[ "$SB_ARCHIVE_DIGEST" =~ ^sha256:([0-9a-fA-F]{64})$ ]]; then
  EXPECTED_SHA="${BASH_REMATCH[1],,}"
  ACTUAL_SHA="$(sha256sum "$TMP_DIR/$SB_ARCHIVE" | awk '{print $1}')"
  [[ "$ACTUAL_SHA" == "$EXPECTED_SHA" ]] ||
    die "GitHub API SHA-256 摘要与下载文件不匹配。"
  echo "GitHub API 资产 SHA-256 校验通过。"
  VERIFY_OK=yes
fi

# 没有 API digest 时，再尝试 release 附件里的校验文件。
if [[ "$VERIFY_OK" != yes ]]; then
  mapfile -t CHECKSUM_ASSETS < <(
    python3 - "$TMP_DIR/asset-info.json" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1]))
for asset in data["checksum_candidates"]:
    if asset.get("name") and asset.get("url"):
        print(asset["name"] + "\t" + asset["url"])
PY
  )

  index=0
  for item in "${CHECKSUM_ASSETS[@]}"; do
    checksum_name="${item%%$'\t'*}"
    checksum_url="${item#*$'\t'}"
    [[ -n "$checksum_name" && -n "$checksum_url" ]] || continue

    index=$((index + 1))
    checksum_file="$TMP_DIR/checksum-${index}.txt"
    curl -fsSL "$checksum_url" -o "$checksum_file" || continue

    if python3 - "$TMP_DIR/$SB_ARCHIVE" "$checksum_file" \
      "$SB_ARCHIVE" "$checksum_name" <<'PY'
import hashlib
import pathlib
import re
import sys

archive_path, checksum_path, archive_name, checksum_name = sys.argv[1:]
text = pathlib.Path(checksum_path).read_text(errors="replace")
expected = None

for line in text.splitlines():
    match = re.search(r"\b([0-9a-fA-F]{64})\b", line)
    if not match:
        continue
    fields = line.strip().split()
    listed_name = pathlib.Path(fields[-1].lstrip("*")).name if len(fields) >= 2 else ""
    if listed_name == archive_name:
        expected = match.group(1).lower()
        break

sidecar = (
    pathlib.Path(checksum_name).name.startswith(archive_name)
    and re.search(r"(sha.?256|checksum)", checksum_name, re.I)
)
if expected is None and sidecar:
    hashes = re.findall(r"\b([0-9a-fA-F]{64})\b", text)
    if len(hashes) == 1:
        expected = hashes[0].lower()

if expected is None:
    raise SystemExit(1)

actual = hashlib.sha256(pathlib.Path(archive_path).read_bytes()).hexdigest()
if actual.lower() != expected:
    raise SystemExit(2)

print(f"SHA-256 校验通过：{checksum_name}")
PY
    then
      VERIFY_OK=yes
      break
    else
      rc=$?
      [[ "$rc" -ne 2 ]] || die "checksum 附件的 SHA-256 与下载文件不匹配。"
    fi
  done
fi

if [[ "$VERIFY_OK" != yes ]]; then
  echo "release 附件名称：" >&2
  python3 - "$TMP_DIR/asset-info.json" <<'PY' >&2
import json
import sys
for name in json.load(open(sys.argv[1]))["asset_names"]:
    print("  " + name)
PY
  die "无法验证下载文件的 SHA-256；为安全起见停止安装。"
fi

echo "== 创建独立 sing-box 二进制 =="
# 关键修复：umask 是 077，所以目录权限必须显式指定为 0755。
install -d -o root -g root -m 0755 "$INSTALL_DIR" "$INSTALL_DIR/bin"

python3 - "$TMP_DIR/$SB_ARCHIVE" "$INSTALL_DIR/bin/sing-box" <<'PY'
import pathlib
import shutil
import sys
import tarfile

archive, destination = sys.argv[1:]
with tarfile.open(archive, "r:gz") as package:
    matches = [
        m for m in package.getmembers()
        if pathlib.PurePosixPath(m.name).name == "sing-box" and m.isfile()
    ]
    if len(matches) != 1:
        raise SystemExit("release 压缩包中未找到唯一的 sing-box 可执行文件。")
    source = package.extractfile(matches[0])
    if source is None:
        raise SystemExit("无法读取 sing-box 可执行文件。")
    with open(destination, "wb") as output:
        shutil.copyfileobj(source, output)
PY

chmod 0755 "$INSTALL_DIR" "$INSTALL_DIR/bin" "$INSTALL_DIR/bin/sing-box"
"$INSTALL_DIR/bin/sing-box" version

echo "== 创建专属用户、配置和 Hy2 自签证书 =="
groupadd --system sing-box-racknerd
useradd --system \
  --gid sing-box-racknerd \
  --home-dir /nonexistent \
  --no-create-home \
  --shell /usr/sbin/nologin \
  sing-box-racknerd

install -d -o root -g sing-box-racknerd -m 0750 "$CONFIG_DIR"
install -d -o root -g sing-box-racknerd -m 0750 "$CONFIG_DIR/tls"

VLESS_UUID="$(python3 -c 'import uuid; print(uuid.uuid4())')"
HY2_PASSWORD="$(openssl rand -hex 24)"
REALITY_SHORT_ID="$(openssl rand -hex 8)"

KEYPAIR="$("$INSTALL_DIR/bin/sing-box" generate reality-keypair)"
REALITY_PRIVATE="$(sed -n 's/^PrivateKey:[[:space:]]*//p' <<<"$KEYPAIR" | head -n1)"
REALITY_PUBLIC="$(sed -n 's/^PublicKey:[[:space:]]*//p' <<<"$KEYPAIR" | head -n1)"
[[ -n "$REALITY_PRIVATE" && -n "$REALITY_PUBLIC" ]] ||
  die "无法解析 sing-box 生成的 Reality 密钥。"

openssl req -x509 -newkey ec \
  -pkeyopt ec_paramgen_curve:prime256v1 \
  -nodes -days 3650 \
  -subj "/CN=www.bing.com" \
  -addext "subjectAltName=DNS:www.bing.com" \
  -addext "extendedKeyUsage=serverAuth" \
  -keyout "$CONFIG_DIR/tls/hy2.key" \
  -out "$CONFIG_DIR/tls/hy2.crt"

export REALITY_PORT HY2_PORT BEST_DOMAIN REALITY_PRIVATE REALITY_SHORT_ID
export VLESS_UUID HY2_PASSWORD

python3 - "$CONFIG_DIR/config.json" <<'PY'
import json
import os
import sys

config = {
    "log": {"level": "info", "timestamp": True},
    "inbounds": [
        {
            "type": "vless",
            "tag": "racknerd-reality",
            "listen": "0.0.0.0",
            "listen_port": int(os.environ["REALITY_PORT"]),
            "users": [{
                "uuid": os.environ["VLESS_UUID"],
                "flow": "xtls-rprx-vision"
            }],
            "tls": {
                "enabled": True,
                "server_name": os.environ["BEST_DOMAIN"],
                "reality": {
                    "enabled": True,
                    "handshake": {
                        "server": os.environ["BEST_DOMAIN"],
                        "server_port": 443
                    },
                    "private_key": os.environ["REALITY_PRIVATE"],
                    "short_id": [os.environ["REALITY_SHORT_ID"]]
                }
            }
        },
        {
            "type": "hysteria2",
            "tag": "racknerd-hysteria2",
            "listen": "0.0.0.0",
            "listen_port": int(os.environ["HY2_PORT"]),
            "users": [{"password": os.environ["HY2_PASSWORD"]}],
            "tls": {
                "enabled": True,
                "certificate_path": "/etc/sing-box-racknerd/tls/hy2.crt",
                "key_path": "/etc/sing-box-racknerd/tls/hy2.key"
            }
        }
    ],
    "outbounds": [{"type": "direct", "tag": "direct"}]
}

with open(sys.argv[1], "w") as output:
    json.dump(config, output, indent=2)
    output.write("\n")
PY

chown root:sing-box-racknerd \
  "$CONFIG_DIR/config.json" \
  "$CONFIG_DIR/tls/hy2.crt" \
  "$CONFIG_DIR/tls/hy2.key"
chmod 0640 \
  "$CONFIG_DIR/config.json" \
  "$CONFIG_DIR/tls/hy2.crt" \
  "$CONFIG_DIR/tls/hy2.key"

cat >"$SERVICE_FILE" <<'EOF'
[Unit]
Description=Independent RackNerd sing-box instance
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
User=sing-box-racknerd
Group=sing-box-racknerd
ExecStart=/opt/sing-box-racknerd/bin/sing-box run -c /etc/sing-box-racknerd/config.json
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
LockPersonality=true
RestrictSUIDSGID=true
RestrictRealtime=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "$SERVICE_FILE"

echo "== 校验配置并启动独立 sing-box 服务 =="
"$INSTALL_DIR/bin/sing-box" check -c "$CONFIG_DIR/config.json"
systemctl daemon-reload
systemctl enable --now sing-box-racknerd.service
systemctl is-active --quiet sing-box-racknerd.service ||
  die "RackNerd sing-box 未启动；查看：journalctl -u sing-box-racknerd。"

echo "== 创建持久化 UDP 端口跳跃规则 =="
cat >"$CONFIG_DIR/hy2-hop.nft" <<EOF
table ip ${NFT_TABLE} {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    udp dport ${HOP_START}-${HOP_END} dnat to :${HY2_PORT}
  }
}
EOF

nft -c -f "$CONFIG_DIR/hy2-hop.nft"

cat >"$HOP_HELPER" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
nft delete table ip racknerd_hy2_hop 2>/dev/null || true
nft -f /etc/sing-box-racknerd/hy2-hop.nft
EOF
chmod 0700 "$HOP_HELPER"

cat >"$HOP_SERVICE_FILE" <<'EOF'
[Unit]
Description=RackNerd Hysteria2 UDP port hopping
Wants=network-online.target
After=network-online.target nftables.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/apply-racknerd-hy2-hop
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "$HOP_SERVICE_FILE"

systemctl daemon-reload
systemctl enable --now sing-box-racknerd-hy2-hop.service
nft list table ip "$NFT_TABLE"

echo "== 生成分享链接和本地二维码图片 =="
install -d -m 0700 "$QR_DIR"

REALITY_LINK="vless://${VLESS_UUID}@${SERVER_HOST}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${BEST_DOMAIN}&fp=chrome&pbk=${REALITY_PUBLIC}&sid=${REALITY_SHORT_ID}&type=tcp#RackNerd-Reality"
HY2_LINK="hysteria2://${HY2_PASSWORD}@${SERVER_HOST}:${HY2_PORT}/?sni=www.bing.com&insecure=1&mport=${HOP_START}-${HOP_END}#RackNerd-Hy2"

qrencode -t PNG -o "$QR_DIR/RackNerd-Reality.png" "$REALITY_LINK"
qrencode -t PNG -o "$QR_DIR/RackNerd-Hy2.png" "$HY2_LINK"

{
  echo "sing-box version: ${SB_VERSION}"
  echo "Reality SNI: ${BEST_DOMAIN}"
  echo "Reality TLS 1.3 handshake median: ${BEST_SECONDS}s"
  echo "Reality TCP port: ${REALITY_PORT}"
  echo "Hysteria2 UDP port: ${HY2_PORT}"
  echo "Hysteria2 UDP hop range: ${HOP_START}-${HOP_END} -> ${HY2_PORT}"
  echo "Reality share link: ${REALITY_LINK}"
  echo "Hysteria2 share link: ${HY2_LINK}"
  echo "Reality QR image: ${QR_DIR}/RackNerd-Reality.png"
  echo "Hysteria2 QR image: ${QR_DIR}/RackNerd-Hy2.png"
} >"$INFO_FILE"
chmod 0600 "$INFO_FILE"

echo
echo "部署完成；未安装 nginx，也没有运行网页服务。"
echo "Reality TCP 端口：$REALITY_PORT"
echo "Hysteria2 UDP 端口：$HY2_PORT"
echo "Hy2 端口跳跃：UDP $HOP_START-$HOP_END -> UDP $HY2_PORT"
echo
echo "RackNerd-Reality 分享链接："
echo "$REALITY_LINK"
echo
echo "RackNerd-Hy2 分享链接："
echo "$HY2_LINK"
echo
echo "二维码图片："
echo "  $QR_DIR/RackNerd-Reality.png"
echo "  $QR_DIR/RackNerd-Hy2.png"
echo
echo "敏感节点信息文件：$INFO_FILE（权限 600）"
echo
echo "请在云安全组/主机防火墙放行："
echo "  TCP $REALITY_PORT"
echo "  UDP $HY2_PORT"
echo "  UDP $HOP_START-$HOP_END"
echo
echo "卸载本脚本创建的节点资源："
echo "  sudo bash $0 uninstall"
echo
echo "脚本不会自动修改防火墙规则、云安全组或卸载系统依赖包。"
