#!/bin/bash

set -euo pipefail

readonly TARGET_VERSION=13
readonly MIN_FREE_MB=3072
readonly UNIT_NAME="envdeploy-upgrade"
readonly LOG_FILE="/var/log/envdeploy-upgrade.log"

if [ "$(id -u)" -ne 0 ]; then
  echo "Error: Please run this script as root"
  exit 1
fi

codename_of() {
  case "$1" in
    11) echo "bullseye" ;;
    12) echo "bookworm" ;;
    13) echo "trixie" ;;
    *) return 1 ;;
  esac
}

read_version() {
  (
    . /etc/os-release
    if [ "${ID:-}" != "debian" ]; then
      echo "Error: This script only supports Debian" >&2
      exit 1
    fi
    echo "${VERSION_ID:-}"
  )
}

check_system() {
  local to_version="$1"
  local free_mb
  free_mb=$(df --output=avail -m / | tail -n 1 | tr -d ' ')
  if [ "$free_mb" -lt "$MIN_FREE_MB" ]; then
    echo "Error: ${free_mb} MB free on /, at least ${MIN_FREE_MB} MB required"
    exit 1
  fi

  if systemd-detect-virt --quiet --container; then
    local kernel_major kernel_minor
    kernel_major=$(uname -r | cut -d. -f1)
    kernel_minor=$(uname -r | cut -d. -f2)
    if [ "$to_version" -ge 13 ] && { [ "$kernel_major" -lt 5 ] || { [ "$kernel_major" -eq 5 ] && [ "$kernel_minor" -lt 4 ]; }; }; then
      echo "Error: This container runs on host kernel $(uname -r); Debian 13 needs 5.4 or newer"
      exit 1
    fi
  fi

  local held
  held=$(apt-mark showhold)
  if [ -n "$held" ]; then
    echo "Warning: Held packages will not be upgraded: $(echo "$held" | tr '\n' ' ')"
  fi
}

list_sources() {
  local file
  for file in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    if [ -f "$file" ]; then
      echo "$file"
    fi
  done
}

rewrite_sources() {
  local from_codename="$1"
  local to_codename="$2"
  local files=()
  mapfile -t files < <(list_sources)

  if [ ${#files[@]} -eq 0 ] || ! grep -q "$from_codename" "${files[@]}"; then
    echo "Error: No APT source names ${from_codename}; edit the sources by hand"
    exit 1
  fi

  tar -czf "/root/apt-sources-${from_codename}.tar.gz" "${files[@]}" 2>/dev/null
  sed -i "s/\b${from_codename}\b/${to_codename}/g" "${files[@]}"

  if [ "$from_codename" = "bullseye" ]; then
    sed -i -E '/non-free-firmware/! s/\bnon-free\b/non-free non-free-firmware/' "${files[@]}"
  fi
}

ensure_security() {
  local codename="$1"
  local files=()
  mapfile -t files < <(list_sources)

  if [ ${#files[@]} -gt 0 ] && grep -q -- "-security" "${files[@]}"; then
    return 1
  fi

  echo "deb https://security.debian.org/debian-security ${codename}-security main contrib non-free non-free-firmware" \
    > /etc/apt/sources.list.d/debian-security.list
  echo "Added the missing Debian security repository (${codename}-security)"
}

run_upgrade() {
  local from_version="$1"
  local to_version=$((from_version + 1))
  local from_codename to_codename
  from_codename=$(codename_of "$from_version")
  to_codename=$(codename_of "$to_version")

  export DEBIAN_FRONTEND=noninteractive
  export APT_LISTCHANGES_FRONTEND=none
  export NEEDRESTART_MODE=a
  local apt_opts=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

  set -o errtrace
  trap 'echo "Error: Upgrade failed. The previous APT sources are in /root/apt-sources-'"$from_codename"'.tar.gz"' ERR

  local had_exim=false
  if dpkg -s exim4-base >/dev/null 2>&1; then
    had_exim=true
  fi

  echo "=== [1/4] Updating Debian ${from_version} (${from_codename}) ==="
  apt-get update
  apt-get "${apt_opts[@]}" full-upgrade

  echo "=== [2/4] Switching APT sources to ${to_codename} ==="
  rewrite_sources "$from_codename" "$to_codename"
  ensure_security "$to_codename" || true
  apt-get update

  echo "=== [3/4] Upgrading to Debian ${to_version} (${to_codename}) ==="
  apt-get "${apt_opts[@]}" upgrade --without-new-pkgs
  apt-get "${apt_opts[@]}" full-upgrade

  echo "=== [4/4] Cleaning up ==="
  if [ "$had_exim" = false ]; then
    local exim_packages=()
    mapfile -t exim_packages < <(dpkg-query -W -f '${Package}\n' 'exim4*' 2>/dev/null || true)
    if [ ${#exim_packages[@]} -gt 0 ]; then
      apt-get "${apt_opts[@]}" purge "${exim_packages[@]}"
    fi
  fi
  apt-get "${apt_opts[@]}" autoremove --purge
  apt-get clean

  echo "=== Upgrade complete: Debian $(cat /etc/debian_version) ==="
}

follow_upgrade() {
  local script_path="$1"
  local start_line main_pid

  systemctl reset-failed "$UNIT_NAME" 2>/dev/null || true
  touch "$LOG_FILE"
  start_line=$(($(wc -l < "$LOG_FILE") + 1))

  systemd-run --quiet --unit="$UNIT_NAME" --setenv=ENVDEPLOY_UPGRADE_CHILD=1 \
    -p StandardOutput="append:$LOG_FILE" -p StandardError="append:$LOG_FILE" \
    /bin/bash "$script_path"

  main_pid=$(systemctl show -p MainPID --value "$UNIT_NAME")
  if [ "${main_pid:-0}" -gt 0 ]; then
    tail -n "+$start_line" -f --pid="$main_pid" "$LOG_FILE"
  else
    tail -n "+$start_line" "$LOG_FILE"
  fi

  if ! tail -n 1 "$LOG_FILE" | grep -q "^=== Upgrade complete"; then
    echo "Error: Upgrade failed, see $LOG_FILE"
    exit 1
  fi
}

main() {
  local version
  version=$(read_version)

  if ! codename_of "$version" >/dev/null; then
    echo "Error: Debian ${version:-unknown} is not supported (11 and 12 only)"
    exit 1
  fi

  if [ "$version" -ge "$TARGET_VERSION" ]; then
    echo "Debian $(cat /etc/debian_version) is already up to date"
    if ensure_security "$(codename_of "$version")"; then
      echo "Apply the pending security updates: apt update && apt full-upgrade -y"
    fi
    exit 0
  fi

  if [ "${ENVDEPLOY_UPGRADE_CHILD:-}" = "1" ]; then
    run_upgrade "$version"
    exit 0
  fi

  local to_version=$((version + 1))
  check_system "$to_version"

  echo "This upgrades Debian ${version} to ${to_version}, keeping your existing configuration files."
  echo "It keeps running if this SSH session drops; follow it with: tail -f $LOG_FILE"
  read -r -p "Continue? [y/N] " answer
  if [[ ! "$answer" =~ ^[Yy]$ ]]; then
    echo "Aborted"
    exit 0
  fi

  follow_upgrade "$(readlink -f "$0")"

  echo ""
  echo "Reboot now to load the new kernel: reboot"
  if [ "$to_version" -lt "$TARGET_VERSION" ]; then
    echo "After the reboot, run this script again to continue to Debian ${TARGET_VERSION}"
  fi
}

main
