#!/usr/bin/env bash
#
# bridge_nat.bash — share this host's WAN uplink with a device attached on a LAN
# interface via routed NAT (masquerade), giving that device internet access.
#
#   device (Jetson, Silvus, USB-eth widget)  <--[LAN_IF]--  host  --[WAN_IF]-->  internet
#
# Supersedes the per-device forks bridge.bash / bridge_usb_silvus.bash, which
# differed only in a hardcoded enx* interface name.
#
# This is routed NAT, not an L2 bridge: a wifi uplink in station mode cannot carry
# foreign source MACs without 4addr/WDS, so a true bridge is not possible. The
# attached device keeps its own subnet and is masqueraded behind the host.
#
# Usage:
#   bridge_nat.bash <lan_if> [--wan <if>] [--subnet <cidr>] [--persist]
#   bridge_nat.bash --status [<lan_if>]
#   bridge_nat.bash --remove <lan_if> [--wan <if>]
#
#   <lan_if>          interface facing the attached device (e.g. enx3eaa5574f54c)
#   --wan <if>        uplink interface; defaults to the current default-route device
#   --subnet <cidr>   subnet to masquerade; defaults to <lan_if>'s connected route
#   --persist         also install a systemd unit that reapplies these rules at boot
#   --status          show what is currently loaded
#   --remove          drop the rules and any installed systemd unit
#
# Preconditions:
#   - <lan_if> exists and has an IPv4 address (unless --subnet is given explicitly)
#   - the attached device already routes its default via this host's <lan_if> address
#
# Note on firewalls: rules are inserted at the head of FORWARD so they take effect
# regardless of the chain's default policy. If ufw is ENABLED, its own reload will
# rebuild the chain and discard them — see the warning this script emits.

set -euo pipefail

readonly UNIT_DIR="/etc/systemd/system"
readonly STABLE_PATH="/usr/local/sbin/bridge_nat"

# Become root, preserving arguments (the scripts this replaces dropped them).
if [[ $EUID -ne 0 ]]; then
  echo "-- Becoming root"
  exec sudo "$0" "$@"
fi

## Print a message to stderr and exit non-zero.
# @param $* message text
die() {
  echo "error: $*" >&2
  exit 1
}

## Echo the interface backing the current IPv4 default route.
# @pre a default route exists; dies otherwise
detect_wan() {
  local wan=""
  wan="$(ip -4 route show default | awk '{print $5; exit}')"
  [[ -n $wan ]] || die "no IPv4 default route found; pass --wan explicitly"
  echo "$wan"
}

## Echo the connected subnet (CIDR) reachable on an interface.
# @param $1 interface name
# @pre the interface is up with a kernel-scope link route; dies otherwise
detect_subnet() {
  local iface="$1" subnet=""
  subnet="$(ip -4 route show dev "$iface" proto kernel scope link | awk '{print $1; exit}')"
  [[ -n $subnet ]] || die "no connected IPv4 subnet on $iface; pass --subnet explicitly"
  echo "$subnet"
}

## Verify an interface exists.
# @param $1 interface name
require_iface() {
  ip link show "$1" >/dev/null 2>&1 || die "interface $1 not found (see 'ip -br addr')"
}

## Warn if ufw is enabled, since its reload rebuilds FORWARD and drops our rules.
# @param $1 lan interface
# @param $2 wan interface
warn_if_ufw_enabled() {
  command -v ufw >/dev/null || return 0
  ufw status 2>/dev/null | head -1 | grep -qi "inactive" && return 0
  cat >&2 <<WARN
[warn] ufw is ENABLED. Its reload rebuilds FORWARD and will discard these rules.
       To make them survive, also run:
         ufw route allow in on $1 out on $2
       and add the masquerade to /etc/ufw/before.rules ABOVE the *filter line:
         *nat
         :POSTROUTING ACCEPT [0:0]
         -A POSTROUTING -s <subnet> -o $2 -j MASQUERADE
         COMMIT
WARN
}

## Insert a rule at the head of a chain only if an identical rule is absent.
# @param $1 table name ("filter" or "nat")
# @param $2 chain name
# @param $@ remaining rule specification
insert_rule_once() {
  local table="$1" chain="$2"
  shift 2
  if iptables -t "$table" -C "$chain" "$@" 2>/dev/null; then
    echo "[skip] already present: -t $table $chain $*"
  else
    iptables -t "$table" -I "$chain" 1 "$@"
    echo "[ok]   inserted: -t $table $chain $*"
  fi
}

## Delete a rule if present.
# @param $1 table name
# @param $2 chain name
# @param $@ remaining rule specification
delete_rule_if_present() {
  local table="$1" chain="$2"
  shift 2
  if iptables -t "$table" -C "$chain" "$@" 2>/dev/null; then
    iptables -t "$table" -D "$chain" "$@"
    echo "[ok]   removed: -t $table $chain $*"
  else
    echo "[skip] not present: -t $table $chain $*"
  fi
}

## Apply masquerade and forwarding rules for one interface pair.
# @param $1 lan interface
# @param $2 wan interface
# @param $3 subnet in CIDR form to masquerade
apply_rules() {
  local lan="$1" wan="$2" subnet="$3"

  sysctl -qw net.ipv4.ip_forward=1

  # The masquerade is the rule that actually matters. The two FORWARD accepts are
  # redundant when the policy is ACCEPT, but make the setup correct under a
  # restrictive policy without depending on one being in place.
  insert_rule_once nat POSTROUTING -s "$subnet" -o "$wan" -j MASQUERADE
  insert_rule_once filter FORWARD -i "$wan" -o "$lan" \
    -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  insert_rule_once filter FORWARD -i "$lan" -o "$wan" -j ACCEPT

  warn_if_ufw_enabled "$lan" "$wan"
}

## Remove the rules for one interface pair.
# @param $1 lan interface
# @param $2 wan interface
# @param $3 subnet in CIDR form
remove_rules() {
  local lan="$1" wan="$2" subnet="$3"

  delete_rule_if_present filter FORWARD -i "$lan" -o "$wan" -j ACCEPT
  delete_rule_if_present filter FORWARD -i "$wan" -o "$lan" \
    -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  delete_rule_if_present nat POSTROUTING -s "$subnet" -o "$wan" -j MASQUERADE
}

## Echo the systemd unit name used for one lan interface.
# @param $1 lan interface
unit_name_for() {
  echo "bridge-nat-$1.service"
}

## Install a boot-time unit that reapplies the rules for one interface pair.
# @param $1 lan interface
# @param $2 wan interface
# @param $3 subnet in CIDR form
# @note the subnet is baked in so boot works even when the device is unplugged
install_unit() {
  local lan="$1" wan="$2" subnet="$3"
  local unit=""
  unit="$(unit_name_for "$lan")"

  # Symlink rather than copy: one canonical implementation, stable path for systemd.
  ln -sfn "$(readlink -f "$0")" "$STABLE_PATH"

  cat >"$UNIT_DIR/$unit" <<UNIT
[Unit]
Description=Routed NAT sharing $wan to $lan ($subnet)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$STABLE_PATH $lan --wan $wan --subnet $subnet

[Install]
WantedBy=multi-user.target
UNIT

  systemctl daemon-reload
  systemctl enable "$unit" >/dev/null
  echo "[ok]   installed $unit (reapplies at boot)"
}

## Remove the boot-time unit for one lan interface, if installed.
# @param $1 lan interface
remove_unit() {
  local unit=""
  unit="$(unit_name_for "$1")"

  if [[ -f "$UNIT_DIR/$unit" ]]; then
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
    rm -f "$UNIT_DIR/$unit"
    systemctl daemon-reload
    echo "[ok]   removed $unit"
  else
    echo "[skip] no unit installed for $1"
  fi
}

## Report current NAT and forward state, optionally filtered to one interface.
# @param $1 optional lan interface to filter on
report_status() {
  local lan="${1:-}"

  echo "=== ip_forward ==="
  sysctl -n net.ipv4.ip_forward

  echo "=== masquerade rules (with packet counts) ==="
  iptables -t nat -vnL POSTROUTING --line-numbers | grep -i masq || echo "(none)"

  echo "=== FORWARD (policy + counts) ==="
  iptables -vnL FORWARD --line-numbers | head -2
  if [[ -n $lan ]]; then
    iptables -vnL FORWARD --line-numbers | grep -- "$lan" || echo "(no rules for $lan)"
  fi

  echo "=== boot units ==="
  ls -1 "$UNIT_DIR"/bridge-nat-*.service 2>/dev/null || echo "(none installed)"

  echo "=== ufw ==="
  ufw status 2>/dev/null | head -1 || echo "(ufw not installed)"
}

main() {
  local lan="" wan="" subnet="" action="apply" persist="no"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --wan) wan="${2:-}"; [[ -n $wan ]] || die "--wan needs an interface"; shift 2 ;;
      --subnet) subnet="${2:-}"; [[ -n $subnet ]] || die "--subnet needs a CIDR"; shift 2 ;;
      --persist) persist="yes"; shift ;;
      --status) action="status"; shift ;;
      --remove) action="remove"; shift ;;
      -h | --help) sed -n '2,36p' "$0"; exit 0 ;;
      -*) die "unknown option: $1" ;;
      *) lan="$1"; shift ;;
    esac
  done

  if [[ $action == "status" ]]; then
    report_status "$lan"
    exit 0
  fi

  [[ -n $lan ]] || die "no LAN interface given; see --help"
  [[ -n $wan ]] || wan="$(detect_wan)"
  [[ $lan != "$wan" ]] || die "LAN and WAN interfaces are both $lan"

  if [[ $action == "remove" ]]; then
    [[ -n $subnet ]] || subnet="$(detect_subnet "$lan")"
    remove_rules "$lan" "$wan" "$subnet"
    remove_unit "$lan"
    exit 0
  fi

  require_iface "$lan"
  require_iface "$wan"
  [[ -n $subnet ]] || subnet="$(detect_subnet "$lan")"

  echo "-- lan=$lan  wan=$wan  subnet=$subnet"
  apply_rules "$lan" "$wan" "$subnet"
  [[ $persist == "yes" ]] && install_unit "$lan" "$wan" "$subnet"

  echo "[ok]   done — test with: ssh <device> 'ping -c2 8.8.8.8'"
}

main "$@"
