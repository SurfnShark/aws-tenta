import argparse
import gzip
import hashlib
import json
import subprocess
import tempfile
import time
import urllib.error
from urllib.parse import urlsplit
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path


parser = argparse.ArgumentParser(description="Kontrollera en driftsatt Nordvik testmiljö.")
parser.add_argument("--region", default="eu-north-1")
parser.add_argument("--stack", default="nordvik-tenta")
parser.add_argument("--probe", action="store_true", help="Utlös HTTP larmet i den egna testmiljön.")
parser.add_argument("--lab-ca", type=Path, help="Betrodd PEM fil för labbmiljöns HTTPS certifikat.")
parser.add_argument("--admin-access", choices=("allowed", "blocked"),
                    help="Utfall för WordPress inloggningsväg från denna klient.")
args = parser.parse_args()


def aws(service, command, *params):
    result = subprocess.run(
        ["aws", "--region", args.region, service, command, *params, "--output", "json"],
        check=True, capture_output=True, encoding="utf-8", timeout=60,
    )
    return json.loads(result.stdout) if result.stdout.strip() else {}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def page(url):
    if args.lab_ca:
        target = urlsplit(url)
        require(target.scheme == "https" and target.hostname, "Labbcertifikatet kräver en HTTPS adress.")
        address = f"{target.hostname}:443:{output['AlbDns']}:443"
        with tempfile.TemporaryDirectory() as temporary:
            body = Path(temporary) / "response"
            response = subprocess.run(
                ["curl", "--silent", "--show-error", "--noproxy", "*", "--max-time", "10",
                 "--cacert", str(args.lab_ca), "--connect-to", address,
                 "--output", str(body), "--write-out", "%{http_code}", url],
                check=True, capture_output=True, encoding="utf-8",
            )
            return int(response.stdout), body.read_bytes()
    try:
        with urllib.request.urlopen(url, timeout=7) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as error:
        return error.code, b""


def wait_for(predicate, message, seconds=300):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(8)
    raise TimeoutError(message)


stack = aws("cloudformation", "describe-stacks", "--stack-name", args.stack)["Stacks"][0]
output = {item["OutputKey"]: item["OutputValue"] for item in stack["Outputs"]}
parameters = {item["ParameterKey"]: item["ParameterValue"] for item in stack["Parameters"]}
url = output["PortalUrl"].rstrip("/")
targets = aws("elbv2", "describe-target-health", "--target-group-arn", output["TargetGroupArn"])
healthy = {row["Target"]["Id"] for row in targets["TargetHealthDescriptions"]
           if row["TargetHealth"]["State"] == "healthy"}
group = aws("autoscaling", "describe-auto-scaling-groups",
            "--auto-scaling-group-names", output["Fleet"])["AutoScalingGroups"][0]
zones = {instance["AvailabilityZone"] for instance in group["Instances"] if instance["InstanceId"] in healthy}
require(len(zones) >= 2, "Saknar friska mål i två zoner.")
status, content = page(url)
require(status == 200 and b"Nordvik Fastigheter" in content, "Nordviks portal svarade inte.")
if not url.startswith("https://"):
    require(page(url + "/wp-login.php")[0] == 403, "Inloggning blockerades inte över HTTP.")
if args.admin_access:
    expected = 200 if args.admin_access == "allowed" else 403
    require(page(url + "/wp-login.php")[0] == expected, "Administrativ åtkomst gav fel statuskod.")
db = aws("rds", "describe-db-instances", "--db-instance-identifier", output["DatabaseId"])["DBInstances"][0]
require(not db["PubliclyAccessible"] and db["StorageEncrypted"], "Databasen ska vara privat och krypterad.")
require(db["BackupRetentionPeriod"] >= 1, "RDS saknar automatisk backup.")
private = [item["SubnetIdentifier"] for item in db["DBSubnetGroup"]["Subnets"]]
routes = aws("ec2", "describe-route-tables", "--filters", "Name=association.subnet-id,Values=" + ",".join(private))
covered = {association["SubnetId"] for route in routes["RouteTables"]
           for association in route.get("Associations", []) if association.get("SubnetId") in private}
require(covered == set(private), "Databasens privata routningstabell kunde inte identifieras.")
require(all(all(row.get("GatewayId") == "local" for row in route["Routes"]) for route in routes["RouteTables"]),
        "Databasnätet har en väg utöver lokal routning.")

bucket = output["BackupBucket"]
block = aws("s3api", "get-public-access-block", "--bucket", bucket)["PublicAccessBlockConfiguration"]
require(len(block) == 4 and all(block.values()), "S3 blockerar inte all publik åtkomst.")
lifecycle = aws("s3api", "get-bucket-lifecycle-configuration", "--bucket", bucket)["Rules"]
require(any(rule["Status"] == "Enabled" and rule["Expiration"]["Days"] == int(parameters["BackupDays"])
            and (rule.get("Prefix") or rule.get("Filter", {}).get("Prefix")) == "database/"
            for rule in lifecycle), "S3 livscykelregeln avviker.")
contents = aws("s3api", "list-objects-v2", "--bucket", bucket, "--prefix", "database/").get("Contents", [])
require(contents, "Saknar databasbackup.")
key = max(contents, key=lambda row: row["LastModified"])["Key"]
with tempfile.TemporaryDirectory() as temporary:
    backup = Path(temporary) / "backup.gz"
    info = aws("s3api", "get-object", "--bucket", bucket, "--key", key, str(backup))
    with backup.open("rb") as source:
        checksum = hashlib.file_digest(source, "sha256").hexdigest()
    require(info["Metadata"].get("sha256") == checksum, "Backupens checksumma stämmer inte.")
    has_table = False
    with gzip.open(backup, "rb") as compressed:
        for line in compressed:
            has_table = has_table or b"CREATE TABLE" in line
    require(has_table, "Backupen innehåller ingen tabell.")
print("Portal, två zoner, privat RDS och verifierad S3 backup.")

def metric_points(name):
    now = datetime.now(timezone.utc)
    return aws("cloudwatch", "get-metric-statistics", "--namespace", output["Namespace"],
               "--metric-name", name, "--dimensions", "Name=AutoScalingGroupName,Value=" + output["Fleet"],
               "--start-time", (now - timedelta(minutes=12)).isoformat(), "--end-time", now.isoformat(),
               "--period", "60", "--statistics", "Maximum")["Datapoints"]


def active_streams(log):
    streams = aws("logs", "describe-log-streams", "--log-group-name", output[log])["logStreams"]
    return healthy <= {row["logStreamName"] for row in streams if "lastEventTimestamp" in row}


for metric in ("cpu_usage_active", "mem_used_percent", "disk_used_percent"):
    wait_for(lambda: metric_points(metric), "Mätvärde saknas för " + metric)
for log in ("AccessLog", "ErrorLog"):
    wait_for(lambda: active_streams(log), "Saknar loggar från webbmålen för " + log)
print("CPU, minne, rotdisk och båda logggrupperna verifierade.")

if args.probe:
    require(parameters["EnableProbe"] == "true", "Aktivera testvägen i labbkonfigurationen.")

    def http_alarm(expected):
        response = aws("cloudwatch", "describe-alarms", "--alarm-names", output["HttpAlarm"])
        return response["MetricAlarms"][0]["StateValue"] == expected

    wait_for(lambda: http_alarm("OK"), "Larmets normala tillstånd saknas.")
    current = datetime.now(timezone.utc).second
    if current > 45:
        time.sleep(61 - current)
    require(all(page(url + "/__nordvik_probe")[0] == 503 for _ in range(6)),
            "Testvägen gav inte sex HTTP 503.")
    wait_for(lambda: http_alarm("ALARM"), "HTTP larmet reagerade inte.")
    wait_for(lambda: page(url)[0] == 200 and http_alarm("OK"), "HTTP larmet återgick inte till OK.")
    print("HTTP larmet verifierat från OK till ALARM och tillbaka till OK.")
