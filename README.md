# claudeproxy
# 先修改其中的代理主机ip: # 改为 VPS 公网 IPv4 或 DNS 域名；不带协议、端口或路径。
SERVER_HOST= 120.120.120.110
# 手动开通端口
ensure_input_rule() {
  if ! sudo iptables -C INPUT "$@" 2>/dev/null; then
    sudo iptables -I INPUT 1 "$@"
  fi
}

ensure_input_rule -p tcp --dport 443 -j ACCEPT
ensure_input_rule -p udp --dport 443 -j ACCEPT
ensure_input_rule -p udp --dport 28925:29924 -j ACCEPT

sudo iptables -S INPUT
