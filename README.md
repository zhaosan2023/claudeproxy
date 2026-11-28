# claudeproxy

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
