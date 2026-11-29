# syntax=docker/dockerfile:1
#
# ベース: https://github.com/dockur/proxmox の Dockerfile (無改造部分が大半)
# 変更点:
#   - ENTRYPOINT を entrypoint-wrapper.sh に変更(bridge用ネットワーク設定を先に実行するため)
#   - src/ に generate-interfaces.sh, entrypoint-wrapper.sh を追加
#   - アカウントデータベースの永続化 (persist-accounts.sh、systemd timer、
#     /var/lib/pve-accounts ボリューム。doc/SPEC.md 14節)
# 詳細は doc/SPEC.md を参照。

FROM --platform=linux/amd64 debian:trixie-slim AS base-amd64
FROM --platform=linux/arm64 debian:trixie-slim AS base-arm64

FROM base-${TARGETARCH} AS base

ARG TARGETARCH
ARG VERSION_ARG="0.0"

ARG DEBCONF_NOWARNINGS="yes"
ARG DEBIAN_FRONTEND="noninteractive"
ARG DEBCONF_NONINTERACTIVE_SEEN="true"

SHELL ["/bin/bash", "-c"]

RUN <<EOF
  # Break on errors
  set -Eeuo pipefail

  # Install prerequisites
  apt-get update
  apt-get install -y --no-install-recommends \
    bc \
    jq \
    curl \
    dbus \
    nano \
    wget \
    sudo \
    htop \
    less \
    cpio \
    gosu \
    iotop \
    gnupg \
    procps \
    chrony \
    ipcalc \
    postfix \
    ethtool \
    dnsmasq \
    dnsutils \
    sysstat \
    locales \
    iptables \
    iproute2 \
    ifupdown2 \
    jfsutils \
    xfsprogs \
    e2fsprogs \
    net-tools \
    nfs-common \
    cifs-utils \
    traceroute \
    open-iscsi \
    btrfs-progs \
    bridge-utils \
    iputils-ping \
    netcat-openbsd \
    ca-certificates \
    isc-dhcp-client

  # Add Proxmox archive keyring
  KEY_URL="https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg"
  KEY_PATH="/usr/share/keyrings/proxmox-archive-keyring.gpg"
  URI="http://download.proxmox.com/debian/pve"
  SUITE="trixie"
  COMPONENT="pve-no-subscription"

  curl -fsSL "${KEY_URL}" -o "${KEY_PATH}"

  cat > /etc/apt/sources.list.d/pve.sources <<SOURCES
Types: deb
URIs: ${URI}
Suites: ${SUITE}
Components: ${COMPONENT}
Signed-By: ${KEY_PATH}
SOURCES

  # Prevent services from starting during install
  printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
  chmod +x /usr/sbin/policy-rc.d

  # Stub commands unavailable / problematic in a container build
  # (proxmox-ve pulls in the real kernel package as a hard Depends; we let it
  #  install, but neutralize the postinst hooks that try bootloader/initramfs
  #  operations, then delete the kernel files afterwards — see cleanup below.)
  dpkg-divert --local --rename --add /usr/bin/unshare
  printf '#!/bin/sh\nwhile [ $# -gt 0 ] && [ "$1" != "--" ]; do shift; done\n[ "$1" = "--" ] && \
shift\n[ $# -gt 0 ] && exec "$@"\nexit 0\n' > /usr/bin/unshare
  chmod +x /usr/bin/unshare

  dpkg-divert --local --rename --add /usr/sbin/update-initramfs
  printf '#!/bin/sh\nexit 0\n' > /usr/sbin/update-initramfs
  chmod +x /usr/sbin/update-initramfs

  dpkg-divert --local --rename --add /usr/sbin/ifreload
  printf '#!/bin/sh\n[ "$1" = "-V" ] && printf "%%s\n" "ifupdown2:3.3.0-1+pmx12"\nexit 0\n' > /usr/sbin/ifreload
  chmod +x /usr/sbin/ifreload

  printf '#!/bin/sh\nexit 0\n' > /usr/local/sbin/systemctl
  chmod +x /usr/local/sbin/systemctl

  # pve-manager postinst copies this file — pre-create it so the cp doesn't fail
  mkdir -p /usr/share/doc/pve-manager
  touch /usr/share/doc/pve-manager/aplinfo.dat

  # Install Proxmox VE
  apt-get update
  apt-get install -y --no-install-recommends proxmox-ve

  # Remove enterprise repo added by Proxmox packages — keep only no-subscription
  rm -f /etc/apt/sources.list.d/pve-enterprise.list \
    /etc/apt/sources.list.d/pve-enterprise.sources \
    /etc/apt/sources.list.d/ceph.list \
    /etc/apt/sources.list.d/ceph.sources

  # Disable subscription nag popup
  wget https://github.com/Jamesits/pve-fake-subscription/releases/download/v0.0.11/pve-fake-subscription_0.0.11+git-1_all.deb -O /tmp/sub.deb -q --timeout=10
  apt-get install -y --no-install-recommends /tmp/sub.deb
  rm -f /tmp/sub.deb

  # Prevent system updates
  apt-mark hold proxmox-ve

  # Cleanup
  apt-get remove -y os-prober >/dev/null
  SUDO_FORCE_REMOVE=yes apt-get remove -y sudo
  apt-get autoremove -y
  apt-get clean

  # Generate locale
  locale-gen en_US.UTF-8

  # Mask unneeded services
  ln -sf /dev/null /etc/systemd/system/watchdog-mux.service
  ln -sf /dev/null /etc/systemd/system/systemd-networkd-wait-online.service

  # Disable keyboard request target (for container TTY)
  cat >/etc/systemd/system/kbrequest.target <<KBR
[Unit]
Description=Keyboard Request Target

[Target]
KBR

  # Persist the account database (/etc/passwd, /etc/shadow, ...) on the
  # pve-accounts volume (doc/SPEC.md section 14). The save side is a
  # systemd timer plus a shutdown hook; the restore side runs in
  # entrypoint-wrapper.sh before entrypoint.sh.
  cat >/etc/systemd/system/pve-accounts-save.service <<UNIT
[Unit]
Description=Save account database to the pve-accounts volume
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/persist-accounts.sh save
UNIT

  cat >/etc/systemd/system/pve-accounts-save.timer <<UNIT
[Unit]
Description=Periodically save the account database

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
Unit=pve-accounts-save.service

[Install]
WantedBy=timers.target
UNIT

  mkdir -p /etc/systemd/system/timers.target.wants
  ln -sf /etc/systemd/system/pve-accounts-save.timer \
    /etc/systemd/system/timers.target.wants/pve-accounts-save.timer

  mkdir -p /usr/lib/systemd/system-shutdown
  cat >/usr/lib/systemd/system-shutdown/pve-accounts-save.shutdown <<UNIT
#!/bin/sh
exec /usr/local/bin/persist-accounts.sh save
UNIT
  chmod +x /usr/lib/systemd/system-shutdown/pve-accounts-save.shutdown

  # Fix ifupdown2-pre.service for container (no udev)
  mkdir -p /etc/systemd/system/ifupdown2-pre.service.d
  cat >/etc/systemd/system/ifupdown2-pre.service.d/override.conf <<IUD
[Service]
ExecStart=
ExecStart=/bin/true
IUD

  # Add keyring for pveam
  gpg --keyserver keyserver.ubuntu.com --recv-keys \
    A7BCD1420BFE778E \
    85C25E95A16EB94D \
    39DE63C7D57A32124785E63DB859507D6B1F46D3

  gpg --export \
    A7BCD1420BFE778E \
    85C25E95A16EB94D \
    39DE63C7D57A32124785E63DB859507D6B1F46D3 \
    > /usr/share/doc/pve-manager/trustedkeys.gpg

  rm -rf /root/.gnupg

  # Configure LXC
  sed -i 's/^ConditionVirtualization=!container/#&/' /lib/systemd/system/lxcfs.service

  # Set listening socket to IPv4 instead of IPv6
  echo "LISTEN_IP=\"0.0.0.0\"" >> /etc/default/pveproxy

  # Update PVE banner to display the IPv4 address
  sed -i "s|https://\${urlip}:8006/|http://127.0.0.1:8006|g" /usr/bin/pvebanner
  sed -i "s|https://\${localip}:8006/|http://127.0.0.1:8006|g" /usr/bin/pvebanner
  sed -i "s|the Proxmox Virtual Environment\.|Proxmox for Podman v${VERSION_ARG}.|g" /usr/bin/pvebanner

  # Remove kernel modules and boot files — useless in a container (~960 MB)
  rm -rf /usr/lib/modules
  find /boot -mindepth 1 -delete

  # Remove hardware firmware blobs — no physical hardware in a container (~520 MB)
  rm -rf /usr/lib/firmware

  # Remove GPU/display/media libs — no display server, no GPU passthrough needed
  rm -f \
    /usr/lib/*/libLLVM*.so* \
    /usr/lib/*/libgallium*.so* \
    /usr/lib/*/libvulkan_*.so* \
    /usr/lib/*/libz3.so* \
    /usr/lib/*/libx265.so* \
    /usr/lib/*/libcodec2.so* \
    /usr/lib/*/libavcodec.so* \
    /usr/lib/*/libavfilter.so* \
    /usr/lib/*/libSvtAv1Enc.so* \
    /usr/lib/*/libplacebo.so*

  rm -rf \
    /usr/lib/*/dri \
    /usr/lib/*/gstreamer-1.0

  # Remove share assets not needed at runtime
  rm -rf \
    /usr/share/pocketsphinx \
    /usr/share/X11 \
    /usr/share/alsa \
    /usr/share/fonts \
    /usr/share/grub \
    /usr/share/groff \
    /usr/share/mime \
    /usr/share/man

  # Set username and password
  echo "root:root" | chpasswd

  # Store version number
  echo "$VERSION_ARG" > /etc/version

  # Remove stub
  rm /usr/local/sbin/systemctl

  # Cleanup files
  rm -rf /tmp/* /var/tmp/* /var/lib/apt/lists/*
EOF

WORKDIR /usr/local/bin
COPY --chmod=755 ./src /usr/local/bin/

ENV PASSWORD="root"
ENV NETWORK="N"

EXPOSE 8006

VOLUME /var/lib/vz
VOLUME /var/lib/pve-cluster
VOLUME /var/lib/pve-accounts

STOPSIGNAL SIGRTMIN+3
HEALTHCHECK --interval=60s --timeout=10s --start-period=60s --retries=3 \
    CMD ["curl", "-kLfSs", "http://localhost:8006"]

# 変更点: entrypoint.sh を直接呼ばず、先に generate-interfaces.sh で
# vmbr0(bridge)向けの /etc/network/interfaces を書き出してから
# 本来の entrypoint.sh へ exec する。
ENTRYPOINT ["/usr/local/bin/entrypoint-wrapper.sh"]
CMD ["/sbin/init", "--log-target=console", "--log-level=notice"]
