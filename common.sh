set -euo pipefail

install_runtime() {
    stage=systempaket
    dnf -q install -y httpd php8.3 php8.3-fpm php8.3-mysqlnd \
        php8.3-mbstring php8.3-gd php8.3-xml amazon-efs-utils
    install -d -m 755 /var/www/html /etc/nordvik
    stage=rds-certifikat
    curl --retry 5 -fsSLo /etc/nordvik/rds-ca.pem \
        https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
    cat /etc/pki/tls/certs/ca-bundle.crt /etc/nordvik/rds-ca.pem > /etc/nordvik/php-ca.pem
    chmod 644 /etc/nordvik/php-ca.pem
    printf '%s\n' 'openssl.cafile=/etc/nordvik/php-ca.pem' > /etc/php.d/99-nordvik-rds.ini
    grep -q '^fs-.* /var/www/html efs ' /etc/fstab ||
        printf '%s:/ /var/www/html efs _netdev,tls,iam,noresvport 0 0\n' "$FILES" >> /etc/fstab
    stage=efs-montering
    for attempt in {1..20}; do
        if mountpoint -q /var/www/html || timeout 25 mount /var/www/html; then break; fi
        sleep 6
    done
    mountpoint -q /var/www/html
}
