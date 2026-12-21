# Gantry on Debian, or in a Proxmox LXC container

## One line on Proxmox VE

On the Proxmox host, as root:

    bash -c "$(curl -fsSL https://raw.githubusercontent.com/doctorjz/gantry/main/install/proxmox/install-gantry-proxmox.sh)"

It asks a few questions (each has a default), creates an unprivileged Debian
container that starts with the host, passes the GPU through if you want
hardware encoding, installs Gantry and runs `gantry setup`. Afterwards:

    pct exec <id> -- gantry              # dashboard and HomeKit pairing code
    pct exec <id> -- gantry logs -f
    pct exec <id> -- gantry setup        # change the Protect console or account
    pct exec <id> -- bash /root/install-gantry.sh   # upgrade

## One line on Debian or Ubuntu

    curl -fsSL https://raw.githubusercontent.com/doctorjz/gantry/main/install/linux/install-gantry.sh | sudo bash

The same installer the Proxmox script uses inside the container. Run it again
to upgrade; `GANTRY_UNINSTALL=1` removes Gantry. The settings it takes are at
the top of the script.

## What differs from macOS

| macOS | Linux |
|---|---|
| VideoToolbox (`h264_videotoolbox`) | libx264 `ultrafast` by default; VAAPI, NVENC or V4L2 with `GANTRY_H264_ENCODER` |
| AudioToolbox AAC (`aac_at`) | FFmpeg's own `aac` for AAC-LC (recordings, two-way talk) |
| AudioToolbox AAC-ELD | `libfdk_aac`, needed only if AAC-ELD is offered to HomeKit again. Live view offers Opus only, so stock Debian FFmpeg is enough |
| Bonjour (`dns_sd`) | `mdns-sd`, already in the code |
| Keychain | `protect-password` (mode 600) in the state directory, which `gantry setup` offers to write; or a systemd credential named `protect-password`; or `gantry unlock` after each start |
| launchd | `gantry.service` (systemd) |
| `~/Library/Application Support/gantry` | `$XDG_DATA_HOME/gantry` (`~/.local/share/gantry`), or `/var/lib/gantry` under systemd |

The encoder settings follow Scrypted's HomeKit plugin and its
`ffmpeg-hardware-acceleration.ts`.

## The container

In Proxmox: a Debian 12 or 13 template, unprivileged, 1 core, 512 MB to 1 GB
of RAM and 4 GB of disk.

**Network.** HomeKit finds Gantry by multicast DNS, so the container must be
on the same layer-2 network as your Apple TV or HomePod and your iPhone: put
`net0` on a bridge such as `vmbr0` with that VLAN's tag. Across VLANs, turn on
an mDNS reflector (UniFi: Settings > Networks > Multicast DNS). Allow TCP
51826 to the container, and the console's port 443 from it.

**Hardware encoding (optional).** With an Intel iGPU, in
`/etc/pve/lxc/<id>.conf` (Proxmox 8.2+):

    dev0: /dev/dri/renderD128,gid=<render gid inside the container>

then `apt install intel-media-va-driver vainfo` in the container and set
`GANTRY_H264_ENCODER=vaapi`. libx264 at `ultrafast` is fine for a few cameras
on a modern CPU, so try that first.

## Installing by hand

    apt install ffmpeg
    useradd --system --home-dir /var/lib/gantry --shell /usr/sbin/nologin gantry
    install -d -o gantry -g gantry -m 700 /var/lib/gantry
    install -D -m 755 gantry /usr/local/lib/gantry/gantry      # cargo build --release
    install -m 644 gantry.service /etc/systemd/system/

    # Asks for the console, account and password, and offers to keep the
    # password in /var/lib/gantry/protect-password:
    cd /var/lib/gantry && runuser -u gantry -- /usr/local/lib/gantry/gantry setup --state-dir /var/lib/gantry

    systemctl daemon-reload
    systemctl enable --now gantry
    runuser -u gantry -- /usr/local/lib/gantry/gantry tui --state-dir /var/lib/gantry   # pairing code

Use a local-only Protect user for Gantry, not your Ubiquiti cloud account.

## Making a release

Push a tag such as `v0.1.11-linux.1`. The Linux release workflow tests,
builds x86-64 and ARM64 binaries (glibc 2.31, so Debian 11 and later) and
attaches them with `SHA256SUMS-linux` to that tag's release. Until there is
a release, the installer builds from source, which needs about 1.5 GB of
memory and a few minutes.

## Not yet tested on Linux

The parts that need real hardware: pairing with an actual Home hub, live view
and HomeKit Secure Video from real Protect cameras, and the VAAPI and NVENC
paths, and the Proxmox script itself (it has been linted, not run on a Proxmox
host). Every automated test passes on Debian with stock FFmpeg. The AAC-ELD
streaming test is skipped unless FFmpeg has `libfdk_aac`.
