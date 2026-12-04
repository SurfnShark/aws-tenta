install_runtime
dnf -q install -y amazon-cloudwatch-agent
cat > /etc/httpd/conf.d/nordvik.conf <<'APACHE'
<Directory /var/www/html>
    Options -Indexes
    AllowOverride None
</Directory>
<FilesMatch "^\.?wp-config">
    Require all denied
</FilesMatch>
LogFormat "%t %>s %m %U %D" nordvik
CustomLog /var/log/httpd/nordvik_access.log nordvik
APACHE
if [[ $PROBE == true ]]; then
    printf '%s\n' 'RedirectMatch 503 ^/__nordvik_probe$' >> /etc/httpd/conf.d/nordvik.conf
fi
install -d /etc/systemd/system/httpd.service.d
printf '%s\n' '[Unit]' 'RequiresMountsFor=/var/www/html' > /etc/systemd/system/httpd.service.d/efs.conf
systemctl daemon-reload
httpd -t
systemctl enable --now php-fpm httpd
config=/opt/aws/amazon-cloudwatch-agent/etc/nordvik.json
cat > "$config" <<JSON
{
  "agent": {"metrics_collection_interval": 60},
  "metrics": {
    "namespace": "$NAMESPACE",
    "append_dimensions": {"InstanceId": "@CW@{aws:InstanceId}", "AutoScalingGroupName": "@CW@{aws:AutoScalingGroupName}"},
    "aggregation_dimensions": [["AutoScalingGroupName"]],
    "metrics_collected": {
      "cpu": {"totalcpu": true, "measurement": ["usage_active"]},
      "mem": {"measurement": ["mem_used_percent"]},
      "disk": {"resources": ["/"], "measurement": ["used_percent"]}
    }
  },
  "logs": {"logs_collected": {"files": {"collect_list": [
    {"file_path": "/var/log/httpd/nordvik_access.log", "log_group_name": "$ACCESS_LOG", "log_stream_name": "{instance_id}"},
    {"file_path": "/var/log/httpd/error_log", "log_group_name": "$ERROR_LOG", "log_stream_name": "{instance_id}"}
  ]}}}
}
JSON
sed -i 's/@CW@/$/g' "$config"
/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -c "file:$config" -s
