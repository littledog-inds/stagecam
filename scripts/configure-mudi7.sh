#!/usr/bin/env bash
# Applies or verifies the Multicam "SHOW" Wi-Fi profile on a GL.iNet Mudi 7 (GL-E5800).
# No passwords are stored in this script; SSH prompts on /dev/tty and the Wi-Fi key is either
# kept as-is (--keep-key) or prompted securely (read -rs) and sent over encrypted SSH stdin
# (never in local or remote argv/ps).
#
# Usage:
#   scripts/configure-mudi7.sh --verify            # read-only check against live router
#   scripts/configure-mudi7.sh --dry-run           # print UCI changes without connecting
#   scripts/configure-mudi7.sh --keep-key          # apply radio/security/LAN settings, keep Wi-Fi key
#   scripts/configure-mudi7.sh                     # apply settings and prompt for Wi-Fi key
#
# Options:
#   --ssid <name>       5 GHz SSID (default: SHOW)
#   --channel <ch>      5 GHz channel in 149-165 (default: 149)
#   --country <code>    Regulatory country code (default: US)
#   --router <ip>       Mudi 7 LAN IP (default: 192.168.8.1)
#   --bind <ip>         Optional local source IP (useful when Wi-Fi is secondary to Ethernet)
#   --keep-key          Do not prompt for or overwrite wireless.wifi5g.key
#   --verify            Read-only check of current router config
#   --dry-run           Print planned UCI commands and exit
set -euo pipefail

ssid="SHOW"
channel="149"
country="US"
router="192.168.8.1"
bind_ip=""
keep_key=0
mode="apply"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ssid) ssid="$2"; shift 2 ;;
    --channel) channel="$2"; shift 2 ;;
    --country) country="$2"; shift 2 ;;
    --router) router="$2"; shift 2 ;;
    --bind) bind_ip="$2"; shift 2 ;;
    --keep-key) keep_key=1; shift ;;
    --verify) mode="verify"; shift ;;
    --dry-run) mode="dry-run"; shift ;;
    -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
    *) echo "configure-mudi7: unknown option: $1" >&2; exit 2 ;;
  esac
done

case "$channel" in
  149|153|157|161|165) ;;
  *) echo "configure-mudi7: channel must be 149, 153, 157, 161, or 165 (Nano 5 GHz band); got '$channel'" >&2; exit 2 ;;
esac

if [[ ! "$country" =~ ^[A-Z]{2}$ ]]; then
  echo "configure-mudi7: invalid country code '$country'" >&2; exit 2
fi
if [[ -z "$ssid" || "$ssid" == *$'\n'* ]]; then
  echo "configure-mudi7: SSID must be non-empty and single-line" >&2; exit 2
fi

sh_quote() {
  local s="$1"
  printf "'%s'" "${s//\'/\'\\\'\'}"
}

# Auto-detect local 192.168.8.x source IP on macOS when router is on 192.168.8.0/24 and --bind unset.
if [[ -z "$bind_ip" && "$router" == 192.168.8.* ]] && command -v ifconfig >/dev/null 2>&1; then
  bind_ip=$(ifconfig | awk '/inet 192\.168\.8\./ { print $2; exit }')
fi

ssh_args=(-o StrictHostKeyChecking=accept-new)
[[ -n "$bind_ip" ]] && ssh_args+=(-b "$bind_ip")

if [[ "$mode" == "verify" ]]; then
  {
    printf 'want_ssid=%s\nwant_ch=%s\nwant_cc=%s\n' \
      "$(sh_quote "$ssid")" "$(sh_quote "$channel")" "$(sh_quote "$country")"
    cat <<'REMOTE_VERIFY'
set -eu
fail=0
check() {
  got=$(uci -q get "$1" || echo "<unset>")
  if [ "$got" = "$2" ]; then
    printf "  OK   %s = %s\n" "$1" "$got"
  else
    printf "  FAIL %s = %s (expected %s)\n" "$1" "$got" "$2" >&2
    fail=1
  fi
}
echo "== Verifying Mudi 7 SHOW profile"
check wireless.wifi1.disabled 0
check wireless.wifi1.country "$want_cc"
check wireless.wifi1.channel "$want_ch"
check wireless.wifi1.hwmode 11axa
check wireless.wifi1.htmode HE80
check wireless.wifi1.random_bssid 0
check wireless.wifi5g.disabled 0
check wireless.wifi5g.network lan
check wireless.wifi5g.ssid "$want_ssid"
check wireless.wifi5g.encryption psk2+ccmp
check wireless.wifi5g.sae 0
check wireless.wifi5g.isolate 0
check wireless.wifi5g.hidden 0
check wireless.wifi5g.random_bssid 0
check wireless.wifi5g.ieee80211k 0
check wireless.wifi5g.bss_transition 0
factory=$(uci -q get wireless.wifi5g.factory_macaddr || echo "")
if [ -n "$factory" ]; then
  check wireless.wifi5g.macaddr "$factory"
fi
check wireless.wifi2g.disabled 1
check wireless.wifi6g.disabled 1
check wireless.guest2g.disabled 1
check wireless.guest5g.disabled 1
check wireless.guest6g.disabled 1
check network.lan.isolate 0
check dhcp.lan.leasetime 12h
msnoop=$(cat /sys/devices/virtual/net/br-lan/bridge/multicast_snooping 2>/dev/null || echo "missing")
if [ "$msnoop" = "0" ]; then
  printf "  OK   br-lan multicast_snooping = 0\n"
else
  printf "  FAIL br-lan multicast_snooping = %s (expected 0)\n" "$msnoop" >&2
  fail=1
fi
exit "$fail"
REMOTE_VERIFY
  } | ssh "${ssh_args[@]}" "root@${router}" sh -s
  echo "configure-mudi7: verify OK"
  exit 0
fi

read -r -d '' remote_apply <<'REMOTE_APPLY' || true
set -eu

# 5 GHz radio (Wi-Fi 6, 80 MHz, non-DFS Nano-compatible channel, fixed BSSID)
uci set wireless.wifi1.disabled='0'
uci set wireless.wifi1.country="$cc"
uci set wireless.wifi1.channel="$ch"
uci set wireless.wifi1.hwmode='11axa'
uci set wireless.wifi1.htmode='HE80'
uci set wireless.wifi1.txpower='30'
uci set wireless.wifi1.random_bssid='0'

# 5 GHz SHOW AP (Main LAN, pure WPA2-PSK, client isolation off, factory BSSID)
uci set wireless.wifi5g.disabled='0'
uci set wireless.wifi5g.network='lan'
uci set wireless.wifi5g.ssid="$ssid"
uci set wireless.wifi5g.encryption='psk2+ccmp'
uci set wireless.wifi5g.sae='0'
uci set wireless.wifi5g.isolate='0'
uci set wireless.wifi5g.hidden='0'
uci set wireless.wifi5g.random_bssid='0'
uci set wireless.wifi5g.ieee80211k='0'
uci set wireless.wifi5g.bss_transition='0'
factory=$(uci -q get wireless.wifi5g.factory_macaddr || true)
if [ -n "$factory" ]; then
  uci set wireless.wifi5g.macaddr="$factory"
fi
if [ "$set_key" = "1" ]; then
  uci set wireless.wifi5g.key="$wifi_key"
fi

# Disable 2.4 GHz, 6 GHz, and Guest SSIDs so devices stay on 5 GHz SHOW
uci set wireless.wifi2g.disabled='1'
uci set wireless.wifi6g.disabled='1'
uci set wireless.guest2g.disabled='1'
uci set wireless.guest5g.disabled='1'
uci set wireless.guest6g.disabled='1'

# Main LAN peer-to-peer + 12h DHCP leases
uci set network.lan.isolate='0'
uci set dhcp.lan.leasetime='12h'

uci commit wireless
uci commit network
uci commit dhcp
(sleep 1 && wifi reload) >/dev/null 2>&1 &
echo "configure-mudi7: applied; reloading Wi-Fi (wait ~10s, then re-run with --verify)"
REMOTE_APPLY

if [[ "$mode" == "dry-run" ]]; then
  echo "Target: root@${router}${bind_ip:+ (bind $bind_ip)}"
  echo "SSID='$ssid' channel='$channel' country='$country' keep_key=$keep_key"
  echo "--- remote script ---"
  printf '%s\n' "$remote_apply"
  exit 0
fi

set_key=0
wifi_key=""
if [[ $keep_key == 0 ]]; then
  read -rsp "Wi-Fi passphrase for '$ssid' (leave empty to keep existing): " wifi_key
  echo
  if [[ -n "$wifi_key" ]]; then
    if [[ ${#wifi_key} -lt 8 ]]; then
      echo "configure-mudi7: WPA2 passphrase must be at least 8 characters" >&2
      exit 2
    fi
    set_key=1
  fi
fi

{
  printf 'ssid=%s\nch=%s\ncc=%s\nset_key=%s\nwifi_key=%s\n' \
    "$(sh_quote "$ssid")" "$(sh_quote "$channel")" "$(sh_quote "$country")" \
    "$(sh_quote "$set_key")" "$(sh_quote "$wifi_key")"
  printf '%s\n' "$remote_apply"
} | ssh "${ssh_args[@]}" "root@${router}" sh -s
