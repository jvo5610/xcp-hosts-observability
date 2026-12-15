#!/bin/bash

# DHCP rescue for the physical XCP-ng host "fett".
#
# This intentionally avoids xe-reset-networking. It only moves the management
# interface when the existing management path has no usable local IPv4 path and
# exactly one physical Ethernet PIF has carrier.

set -u

PATH=/opt/xensource/bin:/usr/sbin:/usr/bin:/sbin:/bin
XE=/opt/xensource/bin/xe
MODE="${1:---recover}"
RECOVERY_DELAY_SECONDS="${FETT_RECOVERY_DELAY_SECONDS:-15}"
RECOVERY_VLAN="${FETT_RECOVERY_VLAN:--1}"
RECOVERY_NETWORK_UUID="${FETT_RECOVERY_NETWORK_UUID:-}"

log() {
  logger -t fett-dhcp-recovery -- "$*"
  printf '%s\n' "$*"
}

fail() {
  log "ERROR: $*"
  exit 1
}

xe_get() {
  local uuid="$1"
  local parameter="$2"
  "$XE" pif-param-get uuid="$uuid" param-name="$parameter" 2>/dev/null || true
}

first_uuid() {
  tr ',' '\n' | sed '/^[[:space:]]*$/d' | head -n 1
}

host_uuid() {
  "$XE" host-list name-label="$(hostname)" --minimal 2>/dev/null | first_uuid
}

management_pif_uuid() {
  "$XE" pif-list management=true --minimal 2>/dev/null | first_uuid
}

management_is_usable() {
  local management_uuid management_ip management_device physical_uuid default_gateway

  management_uuid="$(management_pif_uuid)"
  [ -n "$management_uuid" ] || return 1

  management_ip="$(xe_get "$management_uuid" IP)"
  management_device="$(xe_get "$management_uuid" device)"
  [ -n "$management_ip" ] || return 1
  [ -n "$management_device" ] || return 1

  ip -o -4 address show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$management_ip" || return 1
  default_gateway="$(ip -4 route show default | awk '/^default / {print $3; exit}')"
  [ -n "$default_gateway" ] || return 1
  ping -c 1 -W 2 "$default_gateway" >/dev/null 2>&1 || return 1

  physical_uuid="$($XE pif-list host-uuid="$(host_uuid)" device="$management_device" physical=true --minimal 2>/dev/null | first_uuid)"
  [ -n "$physical_uuid" ] || return 1
  [ -r "/sys/class/net/$management_device/carrier" ] || return 1
  [ "$(cat "/sys/class/net/$management_device/carrier" 2>/dev/null)" = "1" ] || return 1

  return 0
}

carrier_pifs() {
  local current_host pif_uuid device carrier

  current_host="$(host_uuid)"
  [ -n "$current_host" ] || return 1

  "$XE" pif-list host-uuid="$current_host" physical=true --minimal 2>/dev/null |
    tr ',' '\n' |
    sed '/^[[:space:]]*$/d' |
    while IFS= read -r pif_uuid; do
      device="$(xe_get "$pif_uuid" device)"
      [ -n "$device" ] || continue
      [ -r "/sys/class/net/$device/carrier" ] || continue
      carrier="$(cat "/sys/class/net/$device/carrier" 2>/dev/null || true)"
      [ "$carrier" = "1" ] || continue
      printf '%s|%s\n' "$pif_uuid" "$device"
    done
}

[ "$(hostname)" = "fett" ] || fail "refusing to run on host $(hostname)"
[ -x "$XE" ] || fail "xe CLI not found at $XE"
case "$MODE" in
  --check|--recover) ;;
  *) fail "usage: $0 [--check|--recover]" ;;
esac

if management_is_usable; then
  log "management network is usable; no recovery needed"
  exit 0
fi

if [ "$MODE" = "--check" ]; then
  fail "management network is not usable; recovery would be attempted at boot"
fi

log "management network is not usable; waiting ${RECOVERY_DELAY_SECONDS}s before DHCP recovery"
sleep "$RECOVERY_DELAY_SECONDS"

if management_is_usable; then
  log "management network recovered during the grace period; no changes made"
  exit 0
fi

HOST_UUID="$(host_uuid)"
[ -n "$HOST_UUID" ] || fail "could not resolve the local XCP-ng host UUID"

log "scanning XAPI for physical NICs"
"$XE" pif-scan host-uuid="$HOST_UUID"

mapfile -t CANDIDATES < <(carrier_pifs)
[ "${#CANDIDATES[@]}" -eq 1 ] || fail "expected exactly one physical NIC with carrier, found ${#CANDIDATES[@]}; use the local console"

PHYSICAL_PIF_UUID="${CANDIDATES[0]%%|*}"
DEVICE="${CANDIDATES[0]#*|}"

if [ "$RECOVERY_VLAN" = "-1" ] || [ "$RECOVERY_VLAN" = "untagged" ]; then
  TARGET_PIF_UUID="$PHYSICAL_PIF_UUID"
  TARGET_INTERFACE="$DEVICE"
else
  MANAGEMENT_PIF_UUID="$(management_pif_uuid)"
  if [ -z "$RECOVERY_NETWORK_UUID" ] && [ -n "$MANAGEMENT_PIF_UUID" ]; then
    RECOVERY_NETWORK_UUID="$(xe_get "$MANAGEMENT_PIF_UUID" network-uuid)"
  fi
  [ -n "$RECOVERY_NETWORK_UUID" ] || fail "management network UUID is unavailable"

  TARGET_PIF_UUID="$($XE pif-list host-uuid="$HOST_UUID" device="$DEVICE" VLAN="$RECOVERY_VLAN" --minimal 2>/dev/null | first_uuid)"
  if [ -z "$TARGET_PIF_UUID" ]; then
    log "creating VLAN ${RECOVERY_VLAN} on ${DEVICE} for the existing management network"
    "$XE" vlan-create network-uuid="$RECOVERY_NETWORK_UUID" pif-uuid="$PHYSICAL_PIF_UUID" vlan="$RECOVERY_VLAN" >/dev/null
    TARGET_PIF_UUID="$($XE pif-list host-uuid="$HOST_UUID" device="$DEVICE" VLAN="$RECOVERY_VLAN" --minimal 2>/dev/null | first_uuid)"
  fi
  [ -n "$TARGET_PIF_UUID" ] || fail "could not resolve the recovery VLAN PIF"
  TARGET_INTERFACE="${DEVICE}.${RECOVERY_VLAN}"
fi

log "requesting a private DHCP address on ${TARGET_INTERFACE}"
"$XE" pif-reconfigure-ip uuid="$TARGET_PIF_UUID" mode=dhcp
"$XE" host-management-reconfigure pif-uuid="$TARGET_PIF_UUID"

for _attempt in $(seq 1 30); do
  RECOVERED_IP="$(xe_get "$TARGET_PIF_UUID" IP)"
  if [ -n "$RECOVERED_IP" ]; then
    log "DHCP recovery active on ${TARGET_INTERFACE}; management IPv4 is ${RECOVERED_IP}"
    exit 0
  fi
  sleep 2
done

fail "DHCP recovery was configured but no IPv4 address was obtained"
