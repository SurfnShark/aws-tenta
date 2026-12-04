signal_result() {
    result=$1
    trap - EXIT
    if [[ -n $work ]]; then rm -rf -- "$work"; fi
    token=$(curl -fsSX PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60') ||
        exit "$result"
    identity=$(curl -fsS -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/instance-id) ||
        exit "$result"
    status=FAILURE
    if [[ $result == 0 ]]; then status=SUCCESS; fi
    if [[ $result != 0 ]]; then
        message="Nordvik startfel. Steg $stage. Kod $result. Rad $error_line."
        printf '%s\n' "$message" > /dev/console
        aws --region "$REGION" logs create-log-stream --log-group-name "$BOOT_LOG" \
            --log-stream-name "$identity-seed" >/dev/null 2>&1 || true
        aws --region "$REGION" logs put-log-events --log-group-name "$BOOT_LOG" \
            --log-stream-name "$identity-seed" \
            --log-events "timestamp=$(date +%s%3N),message=$message" >/dev/null 2>&1 || true
    fi
    aws --region "$REGION" cloudformation signal-resource --stack-name "$STACK" \
        --logical-resource-id SeedServer --unique-id "$identity" --status "$status" || true
    exit "$result"
}
work=''
stage=boot
error_line=okand
set -E
trap 'error_line=$LINENO' ERR
trap 'signal_result "$?"' EXIT
install_runtime
stage=databaspaket
dnf -q install -y mariadb105 php8.3-zip
umask 077
work=$(mktemp -d)
read_secret() {
    aws --region "$REGION" secretsmanager get-secret-value --secret-id "$1" --query SecretString --output text
}
stage=hemligheter
master=$(read_secret "$MASTER_SECRET" | python3 -c 'import json,sys; print(json.load(sys.stdin)["password"])')
application=$(read_secret "$APP_SECRET" | python3 -c 'import json,sys; print(json.load(sys.stdin)["password"])')
administrator=$(read_secret "$ADMIN_SECRET" | python3 -c 'import json,sys; print(json.load(sys.stdin)["password"])')
[[ $application =~ ^[a-zA-Z0-9]{40}$ && $administrator =~ ^[a-zA-Z0-9]{40}$ ]]
escaped_master=$(printf '%s' "$master" | python3 -c \
    'import sys; print(sys.stdin.read().replace(chr(92), chr(92)*2).replace(chr(34), chr(92)+chr(34)))')

cat > "$work/admin.cnf" <<EOF
[client]
host=$DB_HOST
user=nordvikadmin
password="$escaped_master"
ssl-ca=/etc/nordvik/rds-ca.pem
ssl-verify-server-cert
EOF
unset master escaped_master
stage=mariadb
for attempt in {1..20}; do
    if mariadb --defaults-extra-file="$work/admin.cnf" --connect-timeout=5 -Nse 'SELECT 1' >/dev/null; then break; fi
    sleep 6
done
mariadb --defaults-extra-file="$work/admin.cnf" <<SQL
CREATE USER IF NOT EXISTS 'nordvikapp'@'10.62.%' IDENTIFIED BY '$application' REQUIRE SSL;
ALTER USER 'nordvikapp'@'10.62.%' IDENTIFIED BY '$application' REQUIRE SSL;
GRANT ALL PRIVILEGES ON nordvik.* TO 'nordvikapp'@'10.62.%';
SQL
rm "$work/admin.cnf"

cd /var/www/html
stage=wordpressfiler
chmod 755 .
if [[ ! -f wp-includes/version.php ]]; then
    curl --retry 5 -fsSLo "$work/wordpress.tar.gz" "https://wordpress.org/wordpress-$WP_VERSION.tar.gz"
    tar -xzf "$work/wordpress.tar.gz" -C "$work"
    cp -a "$work/wordpress/." .
    chmod -R a+rX /var/www/html
fi
install -d -o apache -g apache -m 755 wp-content/uploads
cat > "$work/wp-config.php" <<PHP
<?php
define('DB_NAME', 'nordvik');
define('DB_USER', 'nordvikapp');
define('DB_PASSWORD', '$application');
define('DB_HOST', '$DB_HOST');
define('DB_CHARSET', 'utf8mb4');
define('DB_COLLATE', '');
define('MYSQL_CLIENT_FLAGS', MYSQLI_CLIENT_SSL);
define('DISALLOW_FILE_MODS', true);
if (isset(\$_SERVER['HTTP_X_FORWARDED_PROTO']) && \$_SERVER['HTTP_X_FORWARDED_PROTO'] === 'https') {
    \$_SERVER['HTTPS'] = 'on';
}
PHP
for key in AUTH_KEY SECURE_AUTH_KEY LOGGED_IN_KEY NONCE_KEY AUTH_SALT SECURE_AUTH_SALT LOGGED_IN_SALT NONCE_SALT; do
    printf "define('%s', '%s');\n" "$key" "$(openssl rand -hex 32)" >> "$work/wp-config.php"
done
cat >> "$work/wp-config.php" <<'PHP'
$table_prefix = 'wp_';
require_once __DIR__ . '/wp-settings.php';
PHP
install -m 640 -o root -g apache "$work/wp-config.php" .wp-config.new
mv .wp-config.new wp-config.php
curl --retry 5 -fsSLo "$work/wp" https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar
stage=wordpressinstallation
php "$work/wp" --allow-root core verify-checksums --version="$WP_VERSION"
if ! php "$work/wp" --allow-root core is-installed; then
    php "$work/wp" --allow-root core install --url="$SITE_URL" --title='Nordvik Fastigheter' \
        --admin_user=nordvikadmin --admin_email="$EMAIL" --skip-email --admin_password="$administrator"
fi
unset administrator
cat > healthz.php <<'PHP'
<?php
define('SHORTINIT', true);
require __DIR__ . '/wp-load.php';
if ((int) $wpdb->get_var('SELECT 1') !== 1) {
    http_response_code(503);
    exit;
}
header('Content-Type: text/plain');
echo "ok\n";
PHP
chmod 644 healthz.php

cat > /etc/nordvik/backup.cnf <<EOF
[client]
host=$DB_HOST
user=nordvikapp
password="$application"
ssl-ca=/etc/nordvik/rds-ca.pem
ssl-verify-server-cert
EOF
unset application
cat > /etc/nordvik/backup.env <<EOF
BUCKET=$BUCKET
REGION=$REGION
EOF
cat > /usr/local/sbin/nordvik-backup <<'BACKUP'
#!/bin/bash
set -euo pipefail
umask 077
source /etc/nordvik/backup.env
dump=$(mktemp)
trap 'rm -f -- "$dump"' EXIT
mariadb-dump --defaults-extra-file=/etc/nordvik/backup.cnf \
    --single-transaction --quick --no-tablespaces nordvik | gzip > "$dump"
gzip -t "$dump"
checksum=$(sha256sum "$dump" | cut -d ' ' -f1)
key="database/nordvik-$(date -u +%Y%m%dT%H%M%SZ).sql.gz"
aws --region "$REGION" s3 cp "$dump" "s3://$BUCKET/$key" \
    --only-show-errors --metadata "sha256=$checksum" --content-type application/gzip
BACKUP
chmod 750 /usr/local/sbin/nordvik-backup
cat > /etc/systemd/system/nordvik-backup.service <<'UNIT'
[Unit]
Description=Nordvik database backup
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nordvik-backup
UNIT
cat > /etc/systemd/system/nordvik-backup.timer <<'UNIT'
[Unit]
Description=Daily Nordvik database backup
[Timer]
OnCalendar=*-*-* 02:15:00 UTC
Persistent=true
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
stage=backup
systemctl enable --now nordvik-backup.timer
systemctl start nordvik-backup.service
