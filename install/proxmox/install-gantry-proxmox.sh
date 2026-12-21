#!/usr/bin/env bash
# Creates a Debian LXC container on this Proxmox VE host and installs Gantry
# in it. Run on the Proxmox host, as root:
#
#     bash -c "$(curl -fsSL https://raw.githubusercontent.com/doctorjz/gantry/main/install/proxmox/install-gantry-proxmox.sh)"
#
# It asks a few questions, each with a default (press Enter to accept), then:
# downloads a Debian template, creates an unprivileged container that starts
# at boot, optionally passes through the GPU for hardware video encoding,
# installs Gantry inside with install/linux/install-gantry.sh, and runs
# `gantry setup`.
#
# Answers can be given ahead as environment variables, and GANTRY_YES=1 takes
# every other default without asking:
#   CTID, CT_HOSTNAME, CT_TEMPLATE_STORAGE, CT_STORAGE, CT_DISK_GB,
#   CT_CORES, CT_MEMORY_MB, CT_BRIDGE, CT_VLAN, CT_IP (dhcp or 192.0.2.20/24),
#   CT_GATEWAY, CT_GPU (yes/no), GANTRY_REPO, GANTRY_REF, GANTRY_VERSION
#
# To upgrade Gantry later, inside the container:
#     curl -fsSL https://raw.githubusercontent.com/doctorjz/gantry/main/install/linux/install-gantry.sh | bash
set -euo pipefail

REPO="${GANTRY_REPO:-doctorjz/gantry}"
REF="${GANTRY_REF:-main}"
RAW="https://raw.githubusercontent.com/$REPO/$REF"

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# ask VAR "Question" default: keeps a value already set in the environment.
ask() {
  local var="$1" question="$2" default="$3" answer
  if [ -n "${!var:-}" ]; then return; fi
  if [ "${GANTRY_YES:-0}" = 1 ] || ! (exec </dev/tty) 2>/dev/null; then
    printf -v "$var" '%s' "$default"; return
  fi
  read -r -p "$question [$default]: " answer </dev/tty
  printf -v "$var" '%s' "${answer:-$default}"
}

[ "$(id -u)" -eq 0 ] || fail "run this as root on the Proxmox host"
command -v pct >/dev/null && command -v pveversion >/dev/null || fail "this must run on a Proxmox VE host"
case "$REPO" in
  YOUR-GITHUB""-USER/*) fail "GANTRY_REPO is not set: edit REPO at the top of this script, or set GANTRY_REPO=owner/name" ;;
esac

cat <<'EOF'

  Gantry for Proxmox VE
  UniFi Protect cameras in Apple Home, in a small Debian container.

EOF

# ------------------------------------------------------------------ answers
storages_with() { pvesm status --content "$1" 2>/dev/null | awk 'NR > 1 && $3 == "active" {print $1}'; }
default_rootfs="$(storages_with rootdir | grep -x local-lvm || storages_with rootdir | head -1)"
default_tmpl="$(storages_with vztmpl | grep -x local || storages_with vztmpl | head -1)"
[ -n "$default_rootfs" ] || fail "no storage here can hold container disks"
[ -n "$default_tmpl" ] || fail "no storage here can hold container templates"

ask CTID "Container ID" "$(pvesh get /cluster/nextid)"
pct status "$CTID" >/dev/null 2>&1 && fail "container $CTID already exists"
ask CT_HOSTNAME "Hostname" "gantry"
ask CT_STORAGE "Storage for the container disk ($(storages_with rootdir | paste -sd ' '))" "$default_rootfs"
ask CT_TEMPLATE_STORAGE "Storage for the Debian template ($(storages_with vztmpl | paste -sd ' '))" "$default_tmpl"
ask CT_DISK_GB "Disk size in GB" "4"
ask CT_CORES "CPU cores" "2"
ask CT_MEMORY_MB "Memory in MB" "1024"
ask CT_BRIDGE "Network bridge (same network as your Apple TV or HomePod)" "vmbr0"
ask CT_VLAN "VLAN tag (blank for none)" ""
ask CT_IP "IPv4 address: dhcp, or a fixed one such as 192.168.1.20/24" "dhcp"
if [ "$CT_IP" != dhcp ]; then ask CT_GATEWAY "Gateway" ""; fi

gpu_default=no
[ -e /dev/dri/renderD128 ] && gpu_default=yes
if [ -e /dev/dri/renderD128 ]; then
  ask CT_GPU "Pass the GPU (/dev/dri/renderD128) through for hardware video encoding? yes/no" "$gpu_default"
else
  CT_GPU=no
fi

net="name=eth0,bridge=$CT_BRIDGE,ip=$CT_IP,ip6=auto"
[ -n "$CT_VLAN" ] && net="$net,tag=$CT_VLAN"
[ "$CT_IP" != dhcp ] && [ -n "${CT_GATEWAY:-}" ] && net="$net,gw=$CT_GATEWAY"

echo
say "Container $CTID ($CT_HOSTNAME): $CT_CORES cores, ${CT_MEMORY_MB} MB, ${CT_DISK_GB} GB on $CT_STORAGE, $net, GPU: $CT_GPU"
if [ "${GANTRY_YES:-0}" != 1 ] && (exec </dev/tty) 2>/dev/null; then
  read -r -p "Create it? [Y/n]: " go </dev/tty
  case "${go:-y}" in y* | Y*) ;; *) fail "nothing was changed" ;; esac
fi

# ----------------------------------------------------------------- template
say "Finding the latest Debian template"
pveam update >/dev/null || warn "could not refresh the template list; using what is known"
# Templates are listed for every processor; take this host's (amd64, arm64).
host_arch="$(dpkg --print-architecture)"
template=""
for release in 13 12; do
  template="$(pveam available --section system |
    awk -v r="debian-$release-standard_" -v a="_$host_arch.tar" 'index($2, r) == 1 && index($2, a) {print $2}' |
    sort -V | tail -1)"
  [ -n "$template" ] && break
done
[ -n "$template" ] || fail "no Debian 12 or 13 template for $host_arch is available"
if ! grep -q "$template" <<<"$(pveam list "$CT_TEMPLATE_STORAGE")"; then
  say "Downloading $template"
  pveam download "$CT_TEMPLATE_STORAGE" "$template" >/dev/null
fi

# ---------------------------------------------------------------- container
say "Creating container $CTID"
pct create "$CTID" "$CT_TEMPLATE_STORAGE:vztmpl/$template" \
  --hostname "$CT_HOSTNAME" \
  --cores "$CT_CORES" --memory "$CT_MEMORY_MB" --swap 512 \
  --rootfs "$CT_STORAGE:$CT_DISK_GB" \
  --net0 "$net" \
  --unprivileged 1 --features nesting=1 \
  --onboot 1 --ostype debian \
  --description "Gantry: UniFi Protect to Apple HomeKit (https://github.com/$REPO)" \
  --tags gantry >/dev/null
pct start "$CTID" || fail "container $CTID did not start. Remove it with: pct destroy $CTID"

say "Waiting for the network"
for _ in $(seq 1 60); do
  pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1 && break
  sleep 1
done
pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1 ||
  fail "container $CTID has no network after a minute; check the bridge, VLAN and address, then: pct destroy $CTID"

pct exec "$CTID" -- bash -c 'export DEBIAN_FRONTEND=noninteractive; apt-get update -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates >/dev/null'

# --------------------------------------------------------------------- GPU
encoder=""
if [ "$CT_GPU" = yes ]; then
  pve_major="$(pveversion | sed -n 's|^pve-manager/\([0-9]*\).*|\1|p')"
  pve_minor="$(pveversion | sed -n 's|^pve-manager/[0-9]*\.\([0-9]*\).*|\1|p')"
  if [ "${pve_major:-0}" -gt 8 ] || { [ "${pve_major:-0}" -eq 8 ] && [ "${pve_minor:-0}" -ge 2 ]; }; then
    say "Passing the GPU through"
    pct exec "$CTID" -- bash -c 'export DEBIAN_FRONTEND=noninteractive; apt-get install -y -qq --no-install-recommends vainfo intel-media-va-driver mesa-va-drivers >/dev/null' ||
      warn "could not install the VAAPI drivers"
    render_gid="$(pct exec "$CTID" -- getent group render | cut -d: -f3)"
    if [ -n "$render_gid" ]; then
      pct set "$CTID" --dev0 "/dev/dri/renderD128,gid=$render_gid" >/dev/null
      pct reboot "$CTID"
      for _ in $(seq 1 30); do
        pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1 && break
        sleep 1
      done
      if pct exec "$CTID" -- vainfo --display drm --device /dev/dri/renderD128 >/dev/null 2>&1; then
        encoder=vaapi
        say "Hardware encoding works: using VAAPI"
      else
        warn "the GPU is there but VAAPI does not answer; using software encoding (libx264)"
      fi
    else
      warn "no render group in the container; using software encoding (libx264)"
    fi
  else
    warn "GPU passthrough needs Proxmox VE 8.2 or later; using software encoding (libx264)"
  fi
fi

# ------------------------------------------------------------------- Gantry
say "Installing Gantry in container $CTID"
installer="$(mktemp)"
trap 'rm -f "$installer"' EXIT
curl -fsSL -o "$installer" "$RAW/install/linux/install-gantry.sh" || fail "could not download $RAW/install/linux/install-gantry.sh"
pct push "$CTID" "$installer" /root/install-gantry.sh --perms 700
pct exec "$CTID" -- env \
  GANTRY_REPO="$REPO" GANTRY_REF="$REF" GANTRY_VERSION="${GANTRY_VERSION:-}" \
  GANTRY_H264_ENCODER="$encoder" GANTRY_SETUP=no \
  bash /root/install-gantry.sh

# Setup asks questions, so it runs here, attached to this terminal.
if (exec </dev/tty) 2>/dev/null; then
  echo
  say "Connecting Gantry to UniFi Protect"
  echo "Use a local-only Protect user made for Gantry, and answer yes to keeping the"
  echo "password, so the service starts on its own."
  echo
  pct exec "$CTID" -- gantry setup </dev/tty || warn "setup did not finish; run it again with: pct exec $CTID -- gantry setup"
fi

ip="$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}')"
cat <<EOF

Done. Gantry runs in container $CTID ($CT_HOSTNAME${ip:+, $ip}) and starts with the host.

  Pairing code and dashboard:  pct exec $CTID -- gantry
  Follow the log:              pct exec $CTID -- gantry logs -f
  Change Protect settings:     pct exec $CTID -- gantry setup
  Upgrade Gantry:              pct exec $CTID -- bash /root/install-gantry.sh

In the Home app: tap +, Add Accessory, then scan the code from the dashboard.
If the Home app does not find Gantry, the container is probably on a different
network from your Apple TV or HomePod: use the same VLAN, or turn on an mDNS
reflector (UniFi: Settings, Networks, Multicast DNS).
EOF
