#!/usr/bin/env bash
# Installs Gantry on Debian or Ubuntu as a systemd service, or upgrades it.
#
#     curl -fsSL https://raw.githubusercontent.com/doctorjz/gantry/main/install/linux/install-gantry.sh | sudo bash
#
# It installs ffmpeg, downloads the Linux release for this machine and checks
# it against the release's checksums (or builds from source if there is no
# release), creates a `gantry` system user, installs the systemd service and,
# on a first install, runs `gantry setup`. Running it again upgrades Gantry
# and keeps its configuration and HomeKit pairing.
#
# Settings, all optional, given as environment variables:
#   GANTRY_REPO=owner/name        the GitHub repository (default below)
#   GANTRY_REF=main               branch or tag to build from source
#   GANTRY_VERSION=v0.1.11        release to install (default: the latest)
#   GANTRY_FROM_SOURCE=auto|yes|no   build from source: if there is no release,
#                                 always, or never (default auto)
#   GANTRY_H264_ENCODER=vaapi     video encoder: libx264 (default), vaapi,
#                                 nvenc or v4l2m2m
#   GANTRY_SETUP=yes|no           run `gantry setup` on a first install (yes)
#   GANTRY_UNINSTALL=1            remove the service and program; keeps
#                                 /var/lib/gantry unless GANTRY_PURGE=1
set -euo pipefail

REPO="${GANTRY_REPO:-doctorjz/gantry}"
REF="${GANTRY_REF:-main}"
VERSION="${GANTRY_VERSION:-}"
FROM_SOURCE="${GANTRY_FROM_SOURCE:-auto}"
ENCODER="${GANTRY_H264_ENCODER:-}"
RUN_SETUP="${GANTRY_SETUP:-yes}"

STATE=/var/lib/gantry
LIBDIR=/usr/local/lib/gantry
PROGRAM="$LIBDIR/gantry"
WRAPPER=/usr/local/bin/gantry
UNIT=/etc/systemd/system/gantry.service
DROPIN=/etc/systemd/system/gantry.service.d

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "run this as root (pipe it to sudo bash)"
command -v systemctl >/dev/null && [ -d /run/systemd/system ] || fail "this needs systemd"
command -v apt-get >/dev/null || fail "this installer is for Debian and Ubuntu (apt-get not found)"

# ---------------------------------------------------------------- uninstall
if [ "${GANTRY_UNINSTALL:-0}" = 1 ]; then
  say "Removing Gantry"
  systemctl disable --now gantry 2>/dev/null || true
  rm -rf "$UNIT" "$DROPIN" "$LIBDIR" "$WRAPPER"
  systemctl daemon-reload
  if [ "${GANTRY_PURGE:-0}" = 1 ]; then
    rm -rf "$STATE"
    userdel gantry 2>/dev/null || true
    say "Removed, with its configuration and HomeKit pairing."
  else
    say "Removed. Configuration and pairing are kept in $STATE (GANTRY_PURGE=1 removes them)."
  fi
  exit 0
fi

case "$REPO" in
  YOUR-GITHUB""-USER/*) fail "GANTRY_REPO is not set: edit REPO at the top of this script, or set GANTRY_REPO=owner/name" ;;
esac

case "$(uname -m)" in
  x86_64 | amd64) arch=linux-x64 ;;
  aarch64 | arm64) arch=linux-arm64 ;;
  *) fail "unsupported processor: $(uname -m)" ;;
esac

export DEBIAN_FRONTEND=noninteractive
say "Installing ffmpeg and tools"
apt-get update -qq
apt-get install -y -qq --no-install-recommends ca-certificates curl ffmpeg tar >/dev/null

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# ------------------------------------------------------------ from a release
from_release() {
  local tag="$VERSION"
  if [ -z "$tag" ]; then
    # The latest release's address ends in its tag.
    tag="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest" 2>/dev/null | sed 's|.*/||')" || return 1
  fi
  case "$tag" in v[0-9]*) ;; *) return 1 ;; esac
  local name="gantry-$tag-$arch.tar.gz" base="https://github.com/$REPO/releases/download/$tag"
  say "Downloading Gantry $tag for $arch"
  curl -fsSL -o "$work/$name" "$base/$name" 2>/dev/null || { warn "release $tag has no $name"; return 1; }
  curl -fsSL -o "$work/SHA256SUMS-linux" "$base/SHA256SUMS-linux" || fail "release $tag has no SHA256SUMS-linux"
  (cd "$work" && grep "  $name\$" SHA256SUMS-linux | sha256sum -c --quiet -) ||
    fail "the download does not match its checksum; nothing was installed"
  mkdir -p "$work/out"
  tar -xzf "$work/$name" -C "$work/out"
  [ -x "$work/out/gantry" ] && [ -f "$work/out/gantry.service" ] || fail "$name is missing files"
}

# --------------------------------------------------------------- from source
from_source() {
  local mem_kb swap_kb
  mem_kb="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
  swap_kb="$(awk '/SwapTotal/ {print $2}' /proc/meminfo)"
  if [ $((mem_kb + swap_kb)) -lt 1500000 ]; then
    warn "building needs about 1.5 GB of memory and swap; this machine has $(((mem_kb + swap_kb) / 1024)) MB"
  fi
  say "Building Gantry from $REPO ($REF). This takes a few minutes."
  apt-get install -y -qq --no-install-recommends build-essential git pkg-config >/dev/null
  # Rust goes in the work directory and is deleted with it.
  export RUSTUP_HOME="$work/rustup" CARGO_HOME="$work/cargo"
  curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path >/dev/null
  git clone -q --depth 1 --branch "$REF" "https://github.com/$REPO.git" "$work/src"
  (cd "$work/src" && "$CARGO_HOME/bin/cargo" build --release --locked -q)
  mkdir -p "$work/out"
  cp "$work/src/target/release/gantry" "$work/out/gantry"
  cp "$work/src/deploy/linux/gantry.service" "$work/out/gantry.service"
}

case "$FROM_SOURCE" in
  yes) from_source ;;
  no) from_release || fail "no Linux release found in $REPO" ;;
  *) from_release || { warn "no usable release; building from source instead"; from_source; } ;;
esac
"$work/out/gantry" --version >/dev/null || fail "the program does not run on this machine"

# ------------------------------------------------------------------ install
first_install=no
[ -f "$STATE/config.toml" ] || first_install=yes

id gantry >/dev/null 2>&1 ||
  useradd --system --home-dir "$STATE" --no-create-home --shell /usr/sbin/nologin gantry
install -d -o gantry -g gantry -m 700 "$STATE"
install -d -m 755 "$LIBDIR"
# Beside the running copy, then renamed over it, so a running daemon keeps
# its old file until it restarts.
install -m 755 "$work/out/gantry" "$PROGRAM.new" && mv -f "$PROGRAM.new" "$PROGRAM"
install -m 644 "$work/out/gantry.service" "$UNIT"

# `gantry` for root and sudo: runs the program as the gantry user with the
# service's state directory, and sends `service ...` to systemd.
cat >"$WRAPPER" <<'EOF'
#!/bin/sh
# Installed by install-gantry.sh. The program itself is /usr/local/lib/gantry/gantry.
set -e
program=/usr/local/lib/gantry/gantry
state=/var/lib/gantry
case "${1:-}" in
  service)
    case "${2:-status}" in
      start | stop | restart | status) exec systemctl "${2:-status}" gantry ;;
      install | uninstall) echo "On Linux the service is installed by install-gantry.sh." >&2; exit 1 ;;
    esac ;;
  --version | --help | -h) exec "$program" "$@" ;;
esac
[ $# -gt 0 ] || set -- tui
case " $* " in *" --state-dir "*) ;; *) set -- "$@" --state-dir "$state" ;; esac
if [ "$(id -un)" = gantry ]; then
  exec "$program" "$@"
elif [ "$(id -u)" -eq 0 ]; then
  cd "$state"
  if [ "$1" = setup ]; then
    runuser -u gantry -- env HOME="$state" "$program" "$@"
    echo "Restarting the service with the new settings..."
    systemctl restart gantry
    exit 0
  fi
  exec runuser -u gantry -- env HOME="$state" "$program" "$@"
else
  exec sudo "$0" "$@"
fi
EOF
chmod 755 "$WRAPPER"

# Hardware encoding, if asked for.
rm -f "$DROPIN/encoder.conf"
if [ -n "$ENCODER" ] && [ "$ENCODER" != libx264 ]; then
  mkdir -p "$DROPIN"
  {
    echo "[Service]"
    echo "Environment=GANTRY_H264_ENCODER=$ENCODER"
    if [ "$ENCODER" = vaapi ] && getent group render >/dev/null; then
      echo "SupplementaryGroups=render"
    fi
  } >"$DROPIN/encoder.conf"
  say "Video encoder: $ENCODER"
fi

systemctl daemon-reload
systemctl enable gantry >/dev/null 2>&1

# -------------------------------------------------------------------- setup
if [ "$first_install" = yes ] && [ "$RUN_SETUP" = yes ]; then
  if (exec </dev/tty) 2>/dev/null; then
    say "First run: connecting to UniFi Protect"
    echo "Use a local-only Protect user made for Gantry. Answer yes to keeping the password,"
    echo "so the service can start on its own."
    echo
    # The service is started by the wrapper once setup has written its settings.
    "$WRAPPER" setup </dev/tty >/dev/tty 2>&1 || warn "setup did not finish; run 'gantry setup' to try again"
  else
    warn "no terminal to ask questions on; run 'gantry setup' next"
  fi
else
  systemctl restart gantry
fi

echo
if [ -f "$STATE/config.toml" ]; then
  say "Gantry $("$PROGRAM" --version | awk '{print $2}') is installed and running."
  echo "  gantry              dashboard and HomeKit pairing code"
  echo "  gantry logs -f      follow the log"
  echo "  gantry setup        change the Protect console or account"
  echo "  gantry service status | restart | stop | start"
else
  say "Gantry is installed. Run 'gantry setup' to connect it to UniFi Protect."
fi
