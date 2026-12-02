#!/usr/bin/env bash
#
# bridge_jetson.bash — zero-argument front end to bridge_nat.bash for a Jetson
# attached over its USB-C device-mode ethernet gadget.
#
#   Jetson (l4tbr0, 192.168.55.1)  <--[USB-C]--  host  --[uplink]-->  internet
#
# bridge_nat.bash already does the NAT correctly but needs both interface names.
# This script supplies them: it finds the USB gadget by walking sysfs for an
# NVIDIA USB vendor ID, picks the host's real uplink out of the default routes,
# and hands both to bridge_nat.bash. It adds no packet-path logic of its own.
#
# Usage:
#   bridge_jetson.bash [--persist] [--lan <if>] [--wan <if>] [--subnet <cidr>]
#   bridge_jetson.bash --detect          show what would be used, change nothing
#   bridge_jetson.bash --status
#   bridge_jetson.bash --remove
#
#   --lan <if>    override the detected Jetson-facing interface
#   --wan <if>    override the detected uplink interface
#   --subnet <c>  the Jetson-facing subnet to look for and masquerade;
#                 defaults to 192.168.55.0/24, the L4T USB gadget subnet
#   --persist     pass through to bridge_nat.bash: install a boot-time unit
#   --detect      print the detection result and exit (needs no root)
#   --status      show current NAT state
#   --remove      tear the rules and any boot unit down; falls back to the
#                 installed boot unit's interfaces if the Jetson is unplugged
#
# Preconditions:
#   - the Jetson is plugged in, booted past its USB gadget coming up, and its
#     interface holds an IPv4 address on this host (NetworkManager does this)
#   - the Jetson already routes its default via this host — L4T ships that way
#
# Detection notes (each of these has bitten a naive version of this script):
#   - the L4T gadget publishes TWO ethernet functions with adjacent MACs, RNDIS
#     and CDC-NCM. Only one is ever live, so candidates are ranked and the dead
#     twin is dropped rather than guessed at.
#   - rndis_host reports operstate "unknown", never "up", so link state is read
#     from carrier and from whether an address was actually assigned.
#   - tailscale/docker/bridge devices are excluded from uplink detection so a VPN
#     default route cannot be mistaken for the WAN.
#   - holding *an* address is not enough: when the gadget comes up but DHCP never
#     completes, NetworkManager assigns a 169.254.x.x link-local, which carries
#     and looks healthy. Masquerading that subnet routes nothing, so candidates
#     are ranked by whether they sit on the Jetson subnet, and the verified
#     subnet is passed to bridge_nat.bash rather than left for it to re-derive.

set -euo pipefail

readonly JETSON_USB_VENDOR="0955"        # NVIDIA Corp — matches every L4T gadget
readonly L4T_GADGET_SUBNET="192.168.55.0/24"
readonly VIRTUAL_IF_RE='^(tailscale|wg|tun|tap|docker|br-|virbr|veth|lo$)'
readonly UNIT_DIR="/etc/systemd/system"    # where bridge_nat.bash installs --persist units

## Print a message to stderr and exit non-zero.
# @param $* message text
die() {
  echo "error: $*" >&2
  exit 1
}

## Echo the path to bridge_nat.bash, which does the actual NAT work.
# @pre a sibling, PATH, or /usr/local/sbin copy exists; dies otherwise
find_bridge_nat() {
  local here="" candidate=""
  here="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"

  for candidate in "$here/bridge_nat.bash" \
                   "$(command -v bridge_nat.bash 2>/dev/null || true)" \
                   "$(command -v bridge_nat 2>/dev/null || true)" \
                   "/usr/local/sbin/bridge_nat"; do
    [[ -n $candidate && -x $candidate ]] && { echo "$candidate"; return 0; }
  done
  die "bridge_nat.bash not found next to $0, on PATH, or in /usr/local/sbin"
}

## Echo "<vid>:<pid>" for the USB device backing an interface, if it has one.
# @param $1 interface name
# @return non-zero when the interface is not USB-attached (PCI NIC, virtual, ...)
# @note the netdev's own sysfs node is the USB *interface*; the IDs live on an
#       ancestor USB *device* node, so this walks up until it finds them
read_usb_ids() {
  local iface="$1" node=""
  node="$(readlink -f "/sys/class/net/$iface/device" 2>/dev/null)" || return 1
  [[ -n $node ]] || return 1

  while [[ -n $node && $node != "/" ]]; do
    if [[ -r "$node/idVendor" && -r "$node/idProduct" ]]; then
      echo "$(<"$node/idVendor"):$(<"$node/idProduct")"
      return 0
    fi
    node="$(dirname "$node")"
  done
  return 1
}

## Echo 1 if the interface has a carrier, 0 otherwise.
# @param $1 interface name
# @note read instead of operstate because rndis_host never reports "up"
read_carrier() {
  cat "/sys/class/net/$1/carrier" 2>/dev/null || echo 0
}

## Echo the interface's first IPv4 address, or nothing.
# @param $1 interface name
read_ipv4() {
  ip -4 -br addr show dev "$1" 2>/dev/null | awk '{print $3; exit}'
}

## Return success when an interface holds the connected route for a subnet.
# @param $1 interface name
# @param $2 subnet in CIDR form, exactly as the kernel renders it (192.168.55.0/24)
# @note the kernel's connected route is the same thing bridge_nat.bash's
#       detect_subnet reads, so matching on it is what guarantees both scripts
#       agree about which subnet is being shared
has_subnet() {
  ip -4 route show dev "$1" proto kernel scope link 2>/dev/null \
    | grep -q "^${2} "
}

## Echo every interface backed by an NVIDIA USB device, one per line.
# @param $1 the Jetson-facing subnet in CIDR form
# @note falls back to any interface addressed on that subnet, which covers a
#       Jetson reached through a dock or a re-badged gadget VID
list_jetson_candidates() {
  local subnet="$1" path="" iface="" ids="" found="no"

  for path in /sys/class/net/*; do
    iface="${path##*/}"
    ids="$(read_usb_ids "$iface" 2>/dev/null || true)"
    if [[ $ids == "$JETSON_USB_VENDOR:"* ]]; then
      echo "$iface"
      found="yes"
    fi
  done
  [[ $found == "yes" ]] && return 0

  for path in /sys/class/net/*; do
    iface="${path##*/}"
    [[ $iface =~ $VIRTUAL_IF_RE ]] && continue
    has_subnet "$iface" "$subnet" && echo "$iface"
  done
  return 0
}

## Echo the single live Jetson-facing interface: the one sitting on the Jetson
## subnet, which is the interface whose traffic bridge_nat.bash will masquerade.
# @param $1 the Jetson-facing subnet in CIDR form
# @pre at least one candidate holds that subnet; dies with the full candidate
#      list otherwise, so the operator can see what was rejected and why
# @note ranks subnet-and-carrying above subnet above merely addressed above
#       carrying, so neither the L4T gadget's dead second ethernet function nor a
#       NetworkManager 169.254 link-local fallback can be selected
detect_lan() {
  local subnet="$1" iface="" addr="" carrier="" best="" best_rank=-1 rank=0
  local -a candidates=()

  mapfile -t candidates < <(list_jetson_candidates "$subnet")
  [[ ${#candidates[@]} -gt 0 ]] \
    || die "no Jetson USB ethernet found (is it plugged in and booted?); pass --lan"

  for iface in "${candidates[@]}"; do
    addr="$(read_ipv4 "$iface")"
    carrier="$(read_carrier "$iface")"
    rank=0
    [[ $carrier == "1" ]] && rank=1
    [[ -n $addr ]] && rank=2
    [[ -n $addr && $carrier == "1" ]] && rank=3
    if has_subnet "$iface" "$subnet"; then
      rank=4
      [[ $carrier == "1" ]] && rank=5
    fi

    if [[ $rank -gt $best_rank ]]; then
      best="$iface"
      best_rank="$rank"
    fi
  done

  if [[ $best_rank -lt 4 ]]; then
    describe_candidates "$subnet" "${candidates[@]}" >&2
    if [[ $best_rank -ge 2 ]]; then
      die "no Jetson interface is on $subnet; closest is $best, holding \
$(read_ipv4 "$best").
         A 169.254.x.x address means NetworkManager fell back to link-local
         because the gadget never got a lease -- masquerading it would route
         nothing. Re-seat the cable or run: nmcli device connect $best
         If this Jetson really uses another range, pass --subnet <cidr>."
    fi
    die "Jetson interface $best has no IPv4 address; bring it up with:
         nmcli device connect $best     (or: dhclient $best)"
  fi

  echo "$best"
}

## Echo the uplink interface: the default route that is neither the Jetson link
## nor a tunnel/container device.
# @param $1 the detected LAN interface, excluded from the search
# @pre a usable default route exists; dies otherwise
# @note routes come back in metric order, so the first survivor is the preferred
#       uplink
detect_wan() {
  local lan="$1" iface="" wan=""

  while read -r iface; do
    [[ -z $iface || $iface == "$lan" ]] && continue
    [[ $iface =~ $VIRTUAL_IF_RE ]] && continue
    wan="$iface"
    break
  done < <(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}')

  [[ -n $wan ]] || die "no usable IPv4 default route (only tunnels/none); pass --wan"
  echo "$wan"
}

## Echo the Jetson's own address on the link.
# @param $1 lan interface
# @note prefers a live ARP neighbour; falls back to host .1 of a /24, where the
#       L4T gadget always puts itself
detect_peer() {
  local iface="$1" peer="" subnet=""

  peer="$(ip -4 neigh show dev "$iface" nud reachable nud stale nud permanent 2>/dev/null \
          | awk '{print $1; exit}')"
  if [[ -z $peer ]]; then
    subnet="$(ip -4 route show dev "$iface" proto kernel scope link | awk '{print $1; exit}')"
    [[ $subnet == */24 ]] && peer="${subnet%.*/24}.1"
  fi
  echo "$peer"
}

## Print one line per candidate interface with the facts used to rank it.
# @param $1 the Jetson-facing subnet in CIDR form, reported per candidate so a
#           rejected interface shows why it lost
# @param $@ interface names
describe_candidates() {
  local subnet="$1" iface="" ids="" driver="" addr="" on_subnet=""
  shift

  echo "-- Jetson USB ethernet candidates"
  for iface in "$@"; do
    ids="$(read_usb_ids "$iface" 2>/dev/null || true)"
    driver="$(basename "$(readlink -f "/sys/class/net/$iface/device/driver" 2>/dev/null)" 2>/dev/null || true)"
    addr="$(read_ipv4 "$iface")"
    on_subnet="no"
    has_subnet "$iface" "$subnet" && on_subnet="yes"
    printf '   %-18s usb=%-10s driver=%-12s carrier=%s addr=%-19s on_%s=%s\n' \
      "$iface" "${ids:--}" "${driver:--}" "$(read_carrier "$iface")" \
      "${addr:-none}" "$subnet" "$on_subnet"
  done
}

## Echo "<lan> <wan> <subnet>" recovered from an installed bridge_nat boot unit.
# @return non-zero unless exactly one unit is installed and parseable
# @note this is what makes --remove work after the Jetson has been unplugged,
#       when live detection has nothing left to look at. Bails out on multiple
#       units rather than guessing which one is the Jetson's.
read_installed_unit() {
  local exec_line="" lan="" wan="" subnet="" arg="" prev="" unit=""
  local -a units=() fields=()

  for unit in "$UNIT_DIR"/bridge-nat-*.service; do
    [[ -r $unit ]] && units+=("$unit")      # an unmatched glob stays literal
  done
  [[ ${#units[@]} -eq 1 ]] || return 1

  exec_line="$(grep -m1 '^ExecStart=' "${units[0]}" 2>/dev/null || true)"
  [[ -n $exec_line ]] || return 1

  read -r -a fields <<<"${exec_line#ExecStart=}"
  lan="${fields[1]:-}"                     # fields[0] is the bridge_nat path
  for arg in "${fields[@]}"; do
    case "$prev" in
      --wan) wan="$arg" ;;
      --subnet) subnet="$arg" ;;
    esac
    prev="$arg"
  done

  [[ -n $lan ]] || return 1
  echo "$lan $wan $subnet"
}

## Print the full detection result without touching any rules.
# @param $1 lan interface
# @param $2 wan interface
# @param $3 the Jetson-facing subnet in CIDR form
report_detection() {
  local lan="$1" wan="$2" subnet="$3" peer="" host_addr=""
  local -a candidates=()

  mapfile -t candidates < <(list_jetson_candidates "$subnet")
  if [[ ${#candidates[@]} -gt 0 ]]; then
    describe_candidates "$subnet" "${candidates[@]}"
  fi

  peer="$(detect_peer "$lan")"
  echo "-- selected"
  host_addr="$(read_ipv4 "$lan")"
  printf '   lan    %s  (host %s)\n' "$lan" "${host_addr:-none}"
  printf '   subnet %s  (masqueraded out %s)\n' "$subnet" "$wan"
  printf '   wan    %s  (%s)\n' "$wan" "$(ip -4 route show default | awk -v d="$wan" '$0 ~ "dev "d {print $1, $2, $3; exit}')"
  printf '   jetson %s\n' "${peer:-unknown}"
}

main() {
  local lan="" wan="" action="apply" bridge_nat="" peer=""
  local unit_lan="" unit_wan="" unit_subnet="" subnet_override="" subnet=""
  local -a persist=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --lan) lan="${2:-}"; [[ -n $lan ]] || die "--lan needs an interface"; shift 2 ;;
      --wan) wan="${2:-}"; [[ -n $wan ]] || die "--wan needs an interface"; shift 2 ;;
      --subnet) subnet_override="${2:-}"
                [[ -n $subnet_override ]] || die "--subnet needs a CIDR"
                shift 2 ;;
      --persist) persist=(--persist); shift ;;
      --detect) action="detect"; shift ;;
      --status) action="status"; shift ;;
      --remove) action="remove"; shift ;;
      -h | --help) awk 'NR > 1 && /^#/ { print; next } NR > 1 { exit }' "$0"; exit 0 ;;
      *) die "unknown option: $1 (see --help)" ;;
    esac
  done

  subnet="${subnet_override:-$L4T_GADGET_SUBNET}"
  bridge_nat="$(find_bridge_nat)"

  # --status needs no interface at all; bridge_nat prints global state.
  if [[ $action == "status" ]]; then
    exec "$bridge_nat" --status ${lan:+"$lan"}
  fi

  # Removal must survive an unplugged Jetson, so it falls back to whatever the
  # boot unit recorded before reaching for live detection. Explicit flags win.
  if [[ $action == "remove" ]]; then
    read -r unit_lan unit_wan unit_subnet <<<"$(read_installed_unit || true)"
    [[ -n $lan ]] || lan="$unit_lan"
    [[ -n $wan ]] || wan="$unit_wan"
    if [[ -z $subnet_override && -n $unit_subnet ]]; then
      subnet="$unit_subnet"
    fi
  fi

  [[ -n $lan ]] || lan="$(detect_lan "$subnet")"
  [[ -n $wan ]] || wan="$(detect_wan "$lan")"

  if [[ $action == "detect" ]]; then
    report_detection "$lan" "$wan" "$subnet"
    exit 0
  fi

  # The subnet is passed through rather than left to bridge_nat.bash's own
  # detect_subnet: an interface can carry more than one connected route, and
  # this one has been verified to be the Jetson's.
  if [[ $action == "remove" ]]; then
    exec "$bridge_nat" --remove "$lan" --wan "$wan" --subnet "$subnet"
  fi

  echo "-- jetson on $lan ($subnet), uplink $wan -> delegating to $(basename "$bridge_nat")"
  "$bridge_nat" "$lan" --wan "$wan" --subnet "$subnet" "${persist[@]}"

  peer="$(detect_peer "$lan")"
  if [[ -n $peer ]]; then
    echo "-- verify: ssh $peer 'ping -c2 8.8.8.8'"
  fi
}

main "$@"
