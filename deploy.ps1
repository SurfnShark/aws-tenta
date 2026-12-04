param(
    [Parameter(Mandatory)] [string] $Configuration,
    [string] $StackName = 'nordvik-tenta',
    [string] $Region = 'eu-north-1',
    [switch] $PreserveFailedResources
)

$ErrorActionPreference = 'Stop'
$env:AWS_PAGER = ''

function Invoke-Aws {
    & aws @args
    if ($LASTEXITCODE -ne 0) { throw "AWS avslutades med kod $LASTEXITCODE." }
}

$plan = Invoke-Aws --region us-east-1 freetier get-account-plan-state --output json |
    ConvertFrom-Json
if ($plan.accountPlanType -ne 'FREE' -or
    $plan.accountPlanStatus -ne 'ACTIVE' -or
    $plan.accountPlanRemainingCredits.amount -le 0) {
    throw 'Driftsättning kräver aktiv Free plan och kvarvarande krediter.'
}

$settings = Get-Content -Raw -LiteralPath $Configuration | ConvertFrom-Json -AsHashtable
foreach ($key in @('AdminCidr','AlarmEmail','BucketName','OperatorPrincipal','ConsultantPrincipal','WordPressVersion')) {
    if (!$settings[$key]) { throw "Konfigurationen saknar $key." }
}
if ($settings.AdminCidr -notmatch '^(\d{1,3}\.){3}\d{1,3}/32$') {
    throw 'Använd labbdatorns publika IPv4 adress med /32.'
}
if ($settings.OperatorPrincipal -eq $settings.ConsultantPrincipal) {
    throw 'Välj två separata identiteter för operatör och konsult.'
}
if ([bool]$settings.CertificateArn -ne [bool]$settings.PortalName) {
    throw 'Ange både PortalName och CertificateArn för HTTPS.'
}
if ($settings.DbMultiAz -eq 'true' -or [int]$settings.DbBackupDays -gt 1) {
    throw 'Labbkörningen använder en databaszon och högst en dags RDS backup.'
}
[void] $settings.Remove('EnableScaling')
$parameters = @($settings.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" })
$template = Join-Path $PSScriptRoot 'nordvik.generated.yaml'

# Bevara en redan aktiverad skalningspolicy vid en vanlig uppdatering.
$existing = & aws --region $Region cloudformation describe-stacks --stack-name $StackName --output json 2>$null
$tracking = 'false'
if ($LASTEXITCODE -eq 0) {
    $state = ($existing | ConvertFrom-Json).Stacks[0]
    if (($state.Parameters | Where-Object ParameterKey -eq EnableScaling).ParameterValue -eq 'true') {
        $tracking = 'true'
    }
}
$common = @('--region', $Region, 'cloudformation', 'deploy', '--stack-name', $StackName,
    '--template-file', $template, '--capabilities', 'CAPABILITY_IAM', '--no-fail-on-empty-changeset')
if ($PreserveFailedResources) { $common += '--disable-rollback' }
$common += @(
    '--parameter-overrides')
Invoke-Aws @common @parameters "EnableScaling=$tracking"
$outputs = Invoke-Aws --region $Region cloudformation describe-stacks --stack-name $StackName `
    --query 'Stacks[0].Outputs' --output json | ConvertFrom-Json
$target = ($outputs | Where-Object OutputKey -eq TargetGroupArn).OutputValue
for ($attempt = 0; $attempt -lt 100; $attempt++) {
    $healthy = Invoke-Aws --region $Region elbv2 describe-target-health --target-group-arn $target `
        --query 'length(TargetHealthDescriptions[?TargetHealth.State==`healthy`])' --output text
    if ([int]$healthy -ge 2) { break }
    Start-Sleep -Seconds 10
}
if ([int]$healthy -lt 2) { throw 'Lastbalanseraren har färre än två friska mål.' }
if ($tracking -eq 'false') { Invoke-Aws @common @parameters 'EnableScaling=true' }
$outputs | Select-Object OutputKey,OutputValue | Format-Table
