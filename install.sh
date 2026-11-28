#!/bin/bash

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "Error: Please run this script as root"
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

systemctl stop apache2 2>/dev/null || true
systemctl disable apache2 2>/dev/null || true
apt remove apache2 -y 2>/dev/null || true

rm -f /etc/apt/sources.list.d/nginx.list
rm -f /usr/share/keyrings/nginx-archive-keyring.gpg
rm -f /etc/apt/preferences.d/99nginx

apt update -y
apt install -y unzip wget curl gnupg screen git rsync build-essential python3 cron lsb-release sqlite3

ENV_SYS_DISTID=$(lsb_release -is | tail -n 1)
ENV_SYS_CODENAME=$(lsb_release -cs | tail -n 1)

case $ENV_SYS_DISTID in
"Ubuntu")
  curl -fsSL https://nginx.org/keys/nginx_signing.key | gpg --dearmor -o /usr/share/keyrings/nginx-archive-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] http://nginx.org/packages/ubuntu ${ENV_SYS_CODENAME} nginx" > /etc/apt/sources.list.d/nginx.list
  echo -e "Package: *\nPin: origin nginx.org\nPin: release o=nginx\nPin-Priority: 900\n" > /etc/apt/preferences.d/99nginx
  ;;
"Debian")
  curl -fsSL https://nginx.org/keys/nginx_signing.key | gpg --dearmor -o /usr/share/keyrings/nginx-archive-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] http://nginx.org/packages/debian ${ENV_SYS_CODENAME} nginx" > /etc/apt/sources.list.d/nginx.list
  echo -e "Package: *\nPin: origin nginx.org\nPin: release o=nginx\nPin-Priority: 900\n" > /etc/apt/preferences.d/99nginx
  ;;
*)
  echo "Warning: Unsupported distribution, using default nginx package"
  ;;
esac

apt update -y && apt dist-upgrade -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
apt install -y nginx

systemctl enable nginx
systemctl restart nginx

curl -fsSL https://bun.sh/install | bash
export BUN_INSTALL="$HOME/.bun"
export PATH="$BUN_INSTALL/bin:$PATH"

if ! grep -q 'BUN_INSTALL' ~/.bashrc 2>/dev/null; then
  {
    echo ''
    echo 'export BUN_INSTALL="$HOME/.bun"'
    echo 'export PATH="$BUN_INSTALL/bin:$PATH"'
  } >> ~/.bashrc
fi

curl -fsSL https://deb.nodesource.com/setup_24.x | bash -
apt install -y nodejs

npm install -g pnpm pm2
pm2 startup systemd -u root --hp /root

curl https://get.acme.sh | sh -s email=admin@example.com --force

echo ""
echo "Installation complete!"
echo "Installed: git, screen, rsync, nginx, bun, node 24 (LTS), npm, pnpm, pm2, acme.sh, build-essential, python3, sqlite3"
