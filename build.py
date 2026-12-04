import re
import sys
from pathlib import Path


root = Path(__file__).resolve().parent
source = (root / "nordvik.yaml").read_text(encoding="utf-8")
for name in ("common", "seed", "web"):
    fragment = (root / f"{name}.sh").read_text(encoding="utf-8").rstrip()
    pattern = rf"^([ ]+)# @{name.upper()}@$"
    source, count = re.subn(
        pattern,
        lambda match: "\n".join(match[1] + line if line else "" for line in fragment.splitlines()),
        source,
        flags=re.MULTILINE,
    )
    expected = 2 if name == "common" else 1
    if count != expected:
        raise ValueError(f"{name}: förväntade {expected} infogningar, fick {count}.")
alarms = []
for name, metric, threshold in (
    ("Cpu", "cpu_usage_active", 80),
    ("Memory", "mem_used_percent", 80),
    ("Disk", "disk_used_percent", 75),
):
    alarms.append(f"""  {name}Alarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      Namespace: !Sub 'Nordvik/${{AWS::StackName}}'
      MetricName: {metric}
      Dimensions: [{{Name: AutoScalingGroupName, Value: !Ref Fleet}}]
      Statistic: Maximum
      Period: 60
      EvaluationPeriods: 3
      DatapointsToAlarm: 2
      Threshold: {threshold}
      ComparisonOperator: GreaterThanThreshold
      TreatMissingData: notBreaching
      AlarmActions: [!Ref AlertTopic]""")
if source.count("  # @RESOURCE_ALARMS@") != 1:
    raise ValueError("Alarmsektionen saknas eller förekommer flera gånger.")
source = source.replace("  # @RESOURCE_ALARMS@", "\n".join(alarms))
destination = Path(sys.argv[1]) if len(sys.argv) > 1 else root / "nordvik.generated.yaml"
destination.write_text(source, encoding="utf-8", newline="\n")
