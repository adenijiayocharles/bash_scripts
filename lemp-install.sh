#!/usr/bin/env bash
# =============================================================================
# LEMP Stack Installer — Nginx, MySQL, PHP
# Ubuntu 22.04 / 24.04
# =============================================================================
set -euo pipefail

# --- VARIABLES ---
PHP_VERSION="8.5"
DB_USER="appuser"
DB_PASSWORD=""
WEB_ROOT="/var/www"
SERVER_IP=$(hostname -I | awk '{print $1}')

# --- COLOURS ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die()   { error "$*"; exit 1; }

# =============================================================================
# PRE-FLIGHT CHECKS
# =============================================================================

[[ $EUID -eq 0 ]] || die "Run this script as root or via sudo."

# Confirm we are on Ubuntu
if ! grep -qi "ubuntu" /etc/os-release 2>/dev/null; then
    die "This script targets Ubuntu. Detected OS does not appear to be Ubuntu."
fi

# Check for required commands
for cmd in apt-get systemctl curl openssl; do
    command -v "$cmd" &>/dev/null || die "Required command not found: $cmd"
done

info "🚀 Starting LEMP stack installation (PHP $PHP_VERSION)..."

# =============================================================================
# GENERATE PASSWORD
# =============================================================================
DB_PASSWORD=$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9!@#$%' | head -c 20)

# =============================================================================
# REMOVE OLD VERSIONS
# =============================================================================
info "🧹 Removing old Nginx, MySQL and PHP packages"

# Stop services gracefully before removal
for svc in nginx mysql php*-fpm; do
    systemctl stop "$svc" 2>/dev/null && info "  Stopped: $svc" || true
done

# Remove Nginx
if dpkg -l | grep -q "^ii.*nginx"; then
    apt-get remove --purge -y -q nginx nginx-common nginx-full nginx-core 2>/dev/null || true
    apt-get autoremove -y -q
    rm -rf /etc/nginx
    info "  ✔ Nginx removed"
else
    info "  No existing Nginx found — skipping"
fi

# Remove MySQL / MariaDB
if dpkg -l | grep -qE "^ii.*(mysql-server|mariadb-server)"; then
    warn "  ⚠️  MySQL removal will DELETE all databases. Proceeding in 5 seconds — Ctrl+C to abort."
    sleep 5
    apt-get remove --purge -y -q mysql-server mysql-client mysql-common \
        mariadb-server mariadb-client mariadb-common 2>/dev/null || true
    apt-get autoremove -y -q
    rm -rf /etc/mysql /var/lib/mysql /var/log/mysql
    info "  ✔ MySQL removed"
else
    info "  No existing MySQL/MariaDB found — skipping"
fi

# Remove all installed PHP versions
PHP_PKGS=$(dpkg -l | awk '/^ii.*php[0-9]/{print $2}' || true)
if [[ -n "$PHP_PKGS" ]]; then
    # shellcheck disable=SC2086
    apt-get remove --purge -y -q $PHP_PKGS 2>/dev/null || true
    apt-get autoremove -y -q
    rm -rf /etc/php
    info "  ✔ PHP packages removed"
else
    info "  No existing PHP packages found — skipping"
fi

# =============================================================================
# UPDATE SYSTEM
# =============================================================================
info "📦 Updating package lists"
apt-get update -q
apt-get upgrade -y -q

# =============================================================================
# NGINX
# =============================================================================
info "🌐 Installing Nginx"
apt-get install -y -q nginx

systemctl enable nginx
systemctl start nginx

NGINX_CONF="/etc/nginx/nginx.conf"
cp "$NGINX_CONF" "${NGINX_CONF}.bak.$(date +%Y%m%d%H%M%S)"

# Hide Nginx version from response headers
if ! grep -q "server_tokens off" "$NGINX_CONF"; then
    sed -i '/http {/a \\tserver_tokens off;' "$NGINX_CONF"
    info "  server_tokens off applied"
fi

nginx -t || die "Nginx config test failed — check $NGINX_CONF"
systemctl reload nginx
info "  ✔ Nginx installed and running"

# =============================================================================
# MYSQL
# =============================================================================
info "🗄  Installing MySQL"
DEBIAN_FRONTEND=noninteractive apt-get install -y -q mysql-server

systemctl enable mysql
systemctl start mysql

info "🔒 Securing MySQL"

mysql --user=root <<SQL
-- Remove anonymous users
DELETE FROM mysql.user WHERE User='';

-- Disallow remote root login
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1');

-- Remove test database
DROP DATABASE IF EXISTS test;
DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';

-- Create application database and user with scoped privileges
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASSWORD}';
GRANT ALL PRIVILEGES ON *.* TO '${DB_USER}'@'localhost';

FLUSH PRIVILEGES;
SQL

info "  ✔ MySQL installed and secured"

# =============================================================================
# PHP
# =============================================================================
info "🐘 Installing PHP $PHP_VERSION and common extensions"

# Add ondrej/php PPA for the latest PHP releases
if ! grep -rq "ondrej/php" /etc/apt/sources.list.d/ 2>/dev/null; then
    apt-get install -y -q software-properties-common
    add-apt-repository -y ppa:ondrej/php
    apt-get update -q
fi

apt-get install -y -q \
    php"${PHP_VERSION}"-fpm \
    php"${PHP_VERSION}"-mysql \
    php"${PHP_VERSION}"-cli \
    php"${PHP_VERSION}"-curl \
    php"${PHP_VERSION}"-mbstring \
    php"${PHP_VERSION}"-xml \
    php"${PHP_VERSION}"-zip \
    php"${PHP_VERSION}"-intl \
    php"${PHP_VERSION}"-bcmath \
    php"${PHP_VERSION}"-gd

# Harden PHP-FPM
PHP_INI="/etc/php/${PHP_VERSION}/fpm/php.ini"
cp "$PHP_INI" "${PHP_INI}.bak.$(date +%Y%m%d%H%M%S)"

php_set() {
    local key="$1" value="$2"
    sed -i "s|^\s*;*\s*${key}\s*=.*|${key} = ${value}|" "$PHP_INI"
}

php_set "expose_php"               "Off"
php_set "display_errors"           "Off"
php_set "log_errors"               "On"
php_set "error_log"                "/var/log/php${PHP_VERSION}-fpm.log"
php_set "allow_url_fopen"          "Off"
php_set "allow_url_include"        "Off"
php_set "session.cookie_httponly"  "1"
php_set "session.cookie_secure"    "1"
php_set "session.use_strict_mode"  "1"
php_set "max_execution_time"       "30"
php_set "upload_max_filesize"      "16M"
php_set "post_max_size"            "18M"
php_set "memory_limit"             "256M"

# Configure OPcache
OPCACHE_INI="/etc/php/${PHP_VERSION}/fpm/conf.d/10-opcache.ini"
cat >> "$OPCACHE_INI" <<EOF

; --- Tuned by lemp-install.sh ---
opcache.enable=1
opcache.memory_consumption=128
opcache.interned_strings_buffer=8
opcache.max_accelerated_files=10000
opcache.revalidate_freq=2
opcache.save_comments=1
EOF

systemctl enable php"${PHP_VERSION}"-fpm
systemctl restart php"${PHP_VERSION}"-fpm
info "  ✔ PHP $PHP_VERSION installed and hardened"

# =============================================================================
# NGINX VIRTUAL HOST — PHP ENABLED
# =============================================================================
info "📝 Configuring Nginx default vhost for PHP"

VHOST_CONF="/etc/nginx/sites-available/default"
cp "$VHOST_CONF" "${VHOST_CONF}.bak.$(date +%Y%m%d%H%M%S)"

cat > "$VHOST_CONF" <<NGINX
server {
    listen 80 default_server;
    listen [::]:80 default_server;

    root ${WEB_ROOT};
    index index.php index.html index.htm;

    server_name _;

    # Security headers
    add_header X-Frame-Options           "SAMEORIGIN"  always;
    add_header X-Content-Type-Options    "nosniff"     always;
    add_header X-XSS-Protection          "1; mode=block" always;
    add_header Referrer-Policy           "strict-origin-when-cross-origin" always;

    location / {
        try_files \$uri \$uri/ =404;
    }

    location ~ \.php$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:/run/php/php${PHP_VERSION}-fpm.sock;
        fastcgi_param SCRIPT_FILENAME \$realpath_root\$fastcgi_script_name;
        include fastcgi_params;
    }

    # Deny access to hidden files (e.g. .htaccess, .env)
    location ~ /\. {
        deny all;
    }

    # Deny access to PHP files inside uploads directory
    location ~* /(?:uploads|files)/.*\.php$ {
        deny all;
    }
}
NGINX

nginx -t || die "Nginx vhost config test failed — check $VHOST_CONF"
systemctl reload nginx
info "  ✔ Nginx vhost configured"

# =============================================================================
# PHP INFO PAGE (smoke test) — delete after verification
# =============================================================================
PHP_TEST="${WEB_ROOT}/phpinfo.php"
echo "<?php phpinfo();" > "$PHP_TEST"
info "🧪 PHP info page written to $PHP_TEST (DELETE this after testing!)"

# =============================================================================
# SAVE CREDENTIALS
# =============================================================================
CREDS_FILE="/root/.lemp_credentials"
cat > "$CREDS_FILE" <<EOF
# LEMP stack credentials — $(date)
# Keep this file secure or delete it once noted.
DB_USER     = ${DB_USER}
DB_PASSWORD = ${DB_PASSWORD}
EOF
chmod 600 "$CREDS_FILE"
info "🔑 Credentials saved to $CREDS_FILE (chmod 600)"

# =============================================================================
# DONE
# =============================================================================
echo ""
echo -e "${GREEN}✅ LEMP stack installation complete!${NC}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo -e "  Nginx   : ${YELLOW}$(nginx -v 2>&1 | grep -o 'nginx/[0-9.]*')${NC}"
echo -e "  MySQL   : ${YELLOW}$(mysql --version | awk '{print $3}')${NC}"
echo -e "  PHP     : ${YELLOW}$(php"${PHP_VERSION}" -r 'echo PHP_VERSION;')${NC}"
echo ""
echo -e "  DB name : ${YELLOW}${DB_NAME}${NC}"
echo -e "  DB user : ${YELLOW}${DB_USER}${NC}"
echo -e "  DB pass : ${YELLOW}${DB_PASSWORD}${NC}  (also in $CREDS_FILE)"
echo ""
echo -e "${YELLOW}⚠️  Next steps:${NC}"
echo "  1. Verify PHP:  http://${SERVER_IP}/phpinfo.php"
echo "  2. Delete test: rm ${PHP_TEST}"
echo "  3. Point your domain at this server and update server_name in $VHOST_CONF"
echo "  4. Install Certbot for HTTPS:  apt install certbot python3-certbot-nginx"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"