# Project 09 - CloudFormation Lifecycle Helper (Windows PowerShell 5.1 & 7+)
# Usage: .\scripts\lifecycle.ps1 <validate|deploy|verify|update|drift|teardown|all>
# Optional env overrides: STACK_NAME, AWS_REGION

param(
    [Parameter(Position = 0)]
    [ValidateSet("validate", "deploy", "verify", "update", "drift", "teardown", "all", "help")]
    [string]$Action = "help"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$Root = Split-Path -Parent $PSScriptRoot
$StackName = if ($env:STACK_NAME) { $env:STACK_NAME } else { "iac-demo-stack" }

$ConfiguredRegion = ""
try {
    $ConfiguredRegion = (aws configure get region 2>$null | Out-String).Trim()
} catch {
    $ConfiguredRegion = ""
}
$Region = if ($env:AWS_REGION) { $env:AWS_REGION } elseif ($ConfiguredRegion) { $ConfiguredRegion } else { "ap-southeast-2" }
$env:AWS_DEFAULT_REGION = $Region

$ConfigPath = Join-Path (Join-Path $Root "site") "config.json"

function Write-Step([string]$Message) {
    Write-Host ""
    Write-Host "== $Message ==" -ForegroundColor Cyan
}

function Invoke-Aws {
    param(
        [Parameter(Mandatory = $true)][string[]]$ArgsList,
        [switch]$AllowFailure
    )
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $output = & aws @ArgsList 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if (-not $AllowFailure -and $exitCode -ne 0) {
        $text = ($output | Out-String).Trim()
        throw "AWS CLI command failed (exit $exitCode): aws $($ArgsList -join ' ')`n$text"
    }
    return $output
}

function Write-Utf8NoBom([string]$Path, [string]$Content) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Get-HttpStatusCode([string]$Url) {
    try {
        $resp = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 15 -ErrorAction Stop
        return [int]$resp.StatusCode
    } catch {
        if ($_.Exception.Response) {
            return [int]$_.Exception.Response.StatusCode
        }
        return 0
    }
}

function Get-StackInfo {
    $raw = Invoke-Aws -ArgsList @("cloudformation", "describe-stacks", "--stack-name", $StackName, "--region", $Region, "--output", "json")
    $json = ($raw | Out-String) | ConvertFrom-Json
    $stack = $json.Stacks[0]
    $outputs = @{}
    if ($stack.Outputs) {
        foreach ($item in $stack.Outputs) {
            $outputs[$item.OutputKey] = $item.OutputValue
        }
    }
    $params = @{}
    if ($stack.Parameters) {
        foreach ($p in $stack.Parameters) {
            $params[$p.ParameterKey] = $p.ParameterValue
        }
    }
    return @{
        Status  = $stack.StackStatus
        Outputs = $outputs
        Params  = $params
    }
}

function Get-ExistingState {
    if (Test-Path $ConfigPath) {
        try {
            return (Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json)
        } catch {
            return $null
        }
    }
    return $null
}

function Publish-SiteConfig {
    param(
        [hashtable]$ChecksOverride = $null,
        [object[]]$ChangeSetOverride = $null,
        [switch]$SyncAssets
    )

    $info = Get-StackInfo
    $o = $info.Outputs
    $p = $info.Params
    $prev = Get-ExistingState

    $checks = [ordered]@{
        siteHttpStatus         = if ($prev -and $prev.checks) { $prev.checks.siteHttpStatus } else { $null }
        dataBucketPublicStatus = if ($prev -and $prev.checks) { $prev.checks.dataBucketPublicStatus } else { $null }
        dynamoSmokeTest        = if ($prev -and $prev.checks) { $prev.checks.dynamoSmokeTest } else { "NOT_RUN" }
        lifecycleStatus        = if ($prev -and $prev.checks) { $prev.checks.lifecycleStatus } else { "Enabled ($($o['ExpirationDays'])d)" }
        ttlStatus              = if ($prev -and $prev.checks) { $prev.checks.ttlStatus } else { if ($o['TtlAttribute'] -ne 'none') { "ENABLED" } else { "DISABLED" } }
        driftStatus            = if ($prev -and $prev.checks) { $prev.checks.driftStatus } else { "NOT_CHECKED" }
        driftedResources       = if ($prev -and $prev.checks -and $prev.checks.driftedResources) { @($prev.checks.driftedResources) } else { @() }
    }

    if ($ChecksOverride) {
        foreach ($key in $ChecksOverride.Keys) {
            $checks[$key] = $ChecksOverride[$key]
        }
    }

    $changeSetList = @()
    if ($null -ne $ChangeSetOverride) {
        $changeSetList = @($ChangeSetOverride)
    } elseif ($prev -and $prev.changeSet) {
        $changeSetList = @($prev.changeSet)
    }

    $publicEnabled = ($o["PublicSiteEnabled"] -eq "true")
    $payload = [ordered]@{
        stackName       = $StackName
        stackStatus     = $info.Status
        projectName     = $p["ProjectName"]
        envName         = $p["EnvName"]
        region          = $Region
        templateVersion = $o["TemplateVersion"]
        updatedAt       = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        outputs         = [ordered]@{
            siteBucket        = if ($o.ContainsKey("SiteBucketName")) { $o["SiteBucketName"] } else { "" }
            dataBucket        = $o["BucketName"]
            dataBucketArn     = $o["BucketArn"]
            tableName         = $o["TableName"]
            tableArn          = $o["TableArn"]
            websiteUrl        = if ($o.ContainsKey("WebsiteURL")) { $o["WebsiteURL"] } else { "" }
            expirationDays    = [int]$o["ExpirationDays"]
            ttlAttribute      = $o["TtlAttribute"]
            publicSiteEnabled = $publicEnabled
        }
        checks          = $checks
        changeSet       = $changeSetList
    }

    $jsonText = $payload | ConvertTo-Json -Depth 6
    Write-Utf8NoBom -Path $ConfigPath -Content $jsonText

    if ($publicEnabled -and $o.ContainsKey("SiteBucketName")) {
        $siteBucket = $o["SiteBucketName"]
        if ($SyncAssets) {
            Write-Step "Uploading dashboard assets to s3://$siteBucket"
            Invoke-Aws -ArgsList @("s3", "sync", "site", "s3://$siteBucket", "--delete", "--exclude", "config.json", "--cache-control", "max-age=60", "--region", $Region) | Out-Null
        }
        Invoke-Aws -ArgsList @("s3", "cp", "site/config.json", "s3://$siteBucket/config.json", "--content-type", "application/json", "--cache-control", "no-cache", "--region", $Region) | Out-Null
        Write-Host "Dashboard URL: $($o['WebsiteURL'])" -ForegroundColor Green
    } else {
        Write-Host "Public site disabled; saved local state to site/config.json." -ForegroundColor Yellow
    }
}

function Invoke-Validate {
    Write-Step "1/2 AWS CloudFormation template syntax validation ($Region)"
    $paramsOut = Invoke-Aws -ArgsList @("cloudformation", "validate-template", "--template-body", "file://template.yaml", "--region", $Region, "--query", "Parameters[].ParameterKey", "--output", "table")
    $paramsOut | Write-Host

    Write-Step "2/2 cfn-lint checks against dev-v1.json and dev-v2.json"
    if (Get-Command cfn-lint -ErrorAction SilentlyContinue) {
        & cfn-lint --parameter-files params/dev-v1.json -- template.yaml
        if ($LASTEXITCODE -ne 0) { throw "cfn-lint failed for params/dev-v1.json" }
        & cfn-lint --parameter-files params/dev-v2.json -- template.yaml
        if ($LASTEXITCODE -ne 0) { throw "cfn-lint failed for params/dev-v2.json" }
        Write-Host "Validation passed: AWS validate-template + cfn-lint (v1 & v2)." -ForegroundColor Green
    } else {
        Write-Host "cfn-lint not installed; skipped extended linting. Install with: pip install cfn-lint" -ForegroundColor Yellow
    }
}

function Invoke-Deploy {
    Write-Step "Deploying v1 stack: $StackName (region: $Region)"
    $exists = $true
    try {
        Invoke-Aws -ArgsList @("cloudformation", "describe-stacks", "--stack-name", $StackName, "--region", $Region) | Out-Null
    } catch {
        $exists = $false
    }

    if (-not $exists) {
        Invoke-Aws -ArgsList @(
            "cloudformation", "create-stack",
            "--stack-name", $StackName,
            "--template-body", "file://template.yaml",
            "--parameters", "file://params/dev-v1.json",
            "--region", $Region
        ) | Out-Null
        Write-Host "Waiting for CREATE_COMPLETE..."
        Invoke-Aws -ArgsList @("cloudformation", "wait", "stack-create-complete", "--stack-name", $StackName, "--region", $Region) | Out-Null
    } else {
        Write-Host "Stack '$StackName' already exists. Refreshing website assets and outputs..." -ForegroundColor Yellow
    }

    Invoke-Aws -ArgsList @(
        "cloudformation", "describe-stacks",
        "--stack-name", $StackName,
        "--region", $Region,
        "--query", "Stacks[0].Outputs[].{Key:OutputKey,Value:OutputValue}",
        "--output", "table"
    ) | Write-Host

    Publish-SiteConfig -SyncAssets -ChangeSetOverride @()
}

function Invoke-Verify {
    Write-Step "Verifying provisioned AWS resources and running smoke tests"
    $info = Get-StackInfo
    $o = $info.Outputs
    $bucket = $o["BucketName"]
    $table = $o["TableName"]
    $url = if ($o.ContainsKey("WebsiteURL")) { $o["WebsiteURL"] } else { "" }

    Write-Host "Data bucket : $bucket"
    Write-Host "DynamoDB    : $table"
    if ($url) { Write-Host "Website URL : $url" }

    # 1. S3 Lifecycle rule
    $lcRaw = Invoke-Aws -ArgsList @("s3api", "get-bucket-lifecycle-configuration", "--bucket", $bucket, "--region", $Region, "--output", "json")
    $lc = ($lcRaw | Out-String) | ConvertFrom-Json
    $expireRule = $lc.Rules | Where-Object { $_.ID -eq "ExpireObjects" } | Select-Object -First 1
    $lcSummary = "$($expireRule.Status) ($($expireRule.Expiration.Days)d)"
    Write-Host "S3 Lifecycle: $lcSummary"

    # 2. DynamoDB billing & TTL
    $ddbRaw = Invoke-Aws -ArgsList @("dynamodb", "describe-table", "--table-name", $table, "--region", $Region, "--query", "Table.[TableStatus,BillingModeSummary.BillingMode]", "--output", "text")
    Write-Host "DynamoDB    : $(($ddbRaw | Out-String).Trim())"

    $ttlStatus = (Invoke-Aws -ArgsList @("dynamodb", "describe-time-to-live", "--table-name", $table, "--region", $Region, "--query", "TimeToLiveDescription.TimeToLiveStatus", "--output", "text") | Out-String).Trim()
    Write-Host "DynamoDB TTL: $ttlStatus"

    # 3. Smoke test: S3 put + DynamoDB put/get using space-safe relative temp files
    $helloTmp = Join-Path $Root "hello-smoke.tmp"
    $itemTmp = Join-Path $Root "ddb-item.tmp"
    $keyTmp = Join-Path $Root "ddb-key.tmp"
    $dynamoResult = "FAILED"
    try {
        Write-Utf8NoBom -Path $helloTmp -Content "hello from CloudFormation ($($o['TemplateVersion']))"
        Invoke-Aws -ArgsList @("s3", "cp", "hello-smoke.tmp", "s3://$bucket/hello.txt", "--region", $Region) | Out-Null

        Write-Utf8NoBom -Path $itemTmp -Content '{"pk":{"S":"demo-1"},"source":{"S":"cloudformation-verify"}}'
        Write-Utf8NoBom -Path $keyTmp -Content '{"pk":{"S":"demo-1"}}'
        Invoke-Aws -ArgsList @("dynamodb", "put-item", "--table-name", $table, "--item", "file://ddb-item.tmp", "--region", $Region) | Out-Null
        $getRaw = Invoke-Aws -ArgsList @("dynamodb", "get-item", "--table-name", $table, "--key", "file://ddb-key.tmp", "--region", $Region, "--output", "json")
        $getObj = ($getRaw | Out-String) | ConvertFrom-Json
        if ($getObj.Item -and $getObj.Item.pk.S -eq "demo-1") {
            $dynamoResult = "PASSED (pk: demo-1)"
        }
    } finally {
        Remove-Item $helloTmp, $itemTmp, $keyTmp -ErrorAction SilentlyContinue
    }
    Write-Host "DynamoDB R/W: $dynamoResult"

    # 4. HTTP checks: public site = 200, private data bucket = 403
    $siteCode = if ($url) { Get-HttpStatusCode -Url $url } else { 0 }
    $privateUrl = "https://$bucket.s3.$Region.amazonaws.com/hello.txt"
    $privateCode = Get-HttpStatusCode -Url $privateUrl
    Write-Host "Site HTTP   : $siteCode (expect 200)"
    Write-Host "Data HTTP   : $privateCode (expect 403)"

    Publish-SiteConfig -ChecksOverride @{
        siteHttpStatus         = $siteCode
        dataBucketPublicStatus = $privateCode
        dynamoSmokeTest        = $dynamoResult
        lifecycleStatus        = $lcSummary
        ttlStatus              = $ttlStatus
    }
}

function Invoke-Update {
    Write-Step "Creating Change Set for v2 (ExpirationDays: 7 -> 3, EnableTtl: false -> true)"
    $csName = "update-v2-$(Get-Date -Format 'yyyyMMdd-HHmmss')"

    Invoke-Aws -ArgsList @(
        "cloudformation", "create-change-set",
        "--stack-name", $StackName,
        "--change-set-name", $csName,
        "--template-body", "file://template.yaml",
        "--parameters", "file://params/dev-v2.json",
        "--change-set-type", "UPDATE",
        "--region", $Region
    ) | Out-Null

    Write-Host "Waiting for Change Set preview..."
    $waitOut = Invoke-Aws -AllowFailure -ArgsList @(
        "cloudformation", "wait", "change-set-create-complete",
        "--stack-name", $StackName,
        "--change-set-name", $csName,
        "--region", $Region
    )

    $descRaw = Invoke-Aws -ArgsList @(
        "cloudformation", "describe-change-set",
        "--stack-name", $StackName,
        "--change-set-name", $csName,
        "--region", $Region,
        "--output", "json"
    )
    $desc = ($descRaw | Out-String) | ConvertFrom-Json

    if ($desc.Status -eq "FAILED") {
        Invoke-Aws -AllowFailure -ArgsList @("cloudformation", "delete-change-set", "--stack-name", $StackName, "--change-set-name", $csName, "--region", $Region) | Out-Null
        if ($desc.StatusReason -like "*didn't contain changes*") {
            Write-Host "No infrastructure changes detected (stack is already at v2)." -ForegroundColor Yellow
            Invoke-Verify
            return
        }
        throw "Change set failed: $($desc.StatusReason)"
    }

    Write-Step "Change Set Preview (In-Place Diff)"
    $changes = @()
    foreach ($c in $desc.Changes) {
        $rc = $c.ResourceChange
        $changes += [PSCustomObject]@{
            logicalId    = $rc.LogicalResourceId
            resourceType = $rc.ResourceType
            action       = $rc.Action
            replacement  = if ($rc.Replacement) { $rc.Replacement } else { "False" }
        }
    }
    $changes | Format-Table -AutoSize

    Write-Step "Executing Change Set $csName"
    Invoke-Aws -ArgsList @(
        "cloudformation", "execute-change-set",
        "--stack-name", $StackName,
        "--change-set-name", $csName,
        "--region", $Region
    ) | Out-Null

    Write-Host "Waiting for UPDATE_COMPLETE..."
    Invoke-Aws -ArgsList @("cloudformation", "wait", "stack-update-complete", "--stack-name", $StackName, "--region", $Region) | Out-Null
    Write-Host "Stack updated cleanly to v2!" -ForegroundColor Green

    Publish-SiteConfig -SyncAssets -ChangeSetOverride $changes
    Invoke-Verify
}

function Invoke-Drift {
    Write-Step "Running CloudFormation Drift Detection on $StackName"
    $detectId = (Invoke-Aws -ArgsList @(
        "cloudformation", "detect-stack-drift",
        "--stack-name", $StackName,
        "--region", $Region,
        "--query", "StackDriftDetectionId",
        "--output", "text"
    ) | Out-String).Trim()

    $status = "DETECTION_IN_PROGRESS"
    $stackDriftStatus = "UNKNOWN"
    while ($status -eq "DETECTION_IN_PROGRESS") {
        Start-Sleep -Seconds 3
        $dRaw = Invoke-Aws -ArgsList @(
            "cloudformation", "describe-stack-drift-detection-status",
            "--stack-drift-detection-id", $detectId,
            "--region", $Region,
            "--output", "json"
        )
        $d = ($dRaw | Out-String) | ConvertFrom-Json
        $status = $d.DetectionStatus
        $stackDriftStatus = $d.StackDriftStatus
    }

    Write-Host "Overall Stack Drift Status: $stackDriftStatus" -ForegroundColor $(if ($stackDriftStatus -eq "IN_SYNC") { "Green" } else { "Yellow" })

    $resRaw = Invoke-Aws -ArgsList @(
        "cloudformation", "describe-stack-resource-drifts",
        "--stack-name", $StackName,
        "--region", $Region,
        "--output", "json"
    )
    $res = ($resRaw | Out-String) | ConvertFrom-Json

    $tableRows = @()
    $driftedNames = @()
    foreach ($r in $res.StackResourceDrifts) {
        $tableRows += [PSCustomObject]@{
            LogicalId   = $r.LogicalResourceId
            Type        = $r.ResourceType
            DriftStatus = $r.StackResourceDriftStatus
        }
        if ($r.StackResourceDriftStatus -ne "IN_SYNC") {
            $driftedNames += "$($r.LogicalResourceId) ($($r.StackResourceDriftStatus))"
        }
    }
    $tableRows | Format-Table -AutoSize

    Publish-SiteConfig -ChecksOverride @{
        driftStatus      = $stackDriftStatus
        driftedResources = $driftedNames
    }
}

function Invoke-Teardown {
    Write-Step "Tearing down stack $StackName ($Region)"
    $dataBucket = ""
    $siteBucket = ""
    $tableName = ""

    try {
        $info = Get-StackInfo
        if ($info.Outputs.ContainsKey("BucketName")) { $dataBucket = $info.Outputs["BucketName"] }
        if ($info.Outputs.ContainsKey("SiteBucketName")) { $siteBucket = $info.Outputs["SiteBucketName"] }
        if ($info.Outputs.ContainsKey("TableName")) { $tableName = $info.Outputs["TableName"] }
    } catch {
        Write-Host "Stack '$StackName' not found; nothing to tear down." -ForegroundColor Yellow
        return
    }

    foreach ($b in @($dataBucket, $siteBucket)) {
        if ($b) {
            Write-Host "Emptying s3://$b ..."
            Invoke-Aws -AllowFailure -ArgsList @("s3", "rm", "s3://$b", "--recursive", "--region", $Region) | Out-Null
        }
    }

    Invoke-Aws -ArgsList @("cloudformation", "delete-stack", "--stack-name", $StackName, "--region", $Region) | Out-Null
    Write-Host "Waiting for DELETE_COMPLETE..."
    Invoke-Aws -ArgsList @("cloudformation", "wait", "stack-delete-complete", "--stack-name", $StackName, "--region", $Region) | Out-Null

    if (Test-Path $ConfigPath) { Remove-Item $ConfigPath -Force }

    Write-Step "Confirming clean teardown (expect Not Found errors below)"
    $sCheck = Invoke-Aws -AllowFailure -ArgsList @("cloudformation", "describe-stacks", "--stack-name", $StackName, "--region", $Region)
    Write-Host "Stack check : $(($sCheck | Select-Object -First 1 | Out-String).Trim())"
    foreach ($b in @($dataBucket, $siteBucket)) {
        if ($b) {
            $bCheck = Invoke-Aws -AllowFailure -ArgsList @("s3api", "head-bucket", "--bucket", $b, "--region", $Region)
            Write-Host "Bucket check: $b -> $(($bCheck | Select-Object -First 1 | Out-String).Trim())"
        }
    }
    if ($tableName) {
        $tCheck = Invoke-Aws -AllowFailure -ArgsList @("dynamodb", "describe-table", "--table-name", $tableName, "--region", $Region)
        Write-Host "Table check : $tableName -> $(($tCheck | Select-Object -First 1 | Out-String).Trim())"
    }
    Write-Host "Teardown complete - zero resources remaining." -ForegroundColor Green
}

Push-Location $Root
try {
    switch ($Action) {
        "validate" { Invoke-Validate }
        "deploy"   { Invoke-Deploy }
        "verify"   { Invoke-Verify }
        "update"   { Invoke-Update }
        "drift"    { Invoke-Drift }
        "teardown" { Invoke-Teardown }
        "all"      { Invoke-Validate; Invoke-Deploy; Invoke-Verify; Invoke-Update; Invoke-Drift; Invoke-Teardown }
        default    { Write-Host "Usage: .\scripts\lifecycle.ps1 <validate|deploy|verify|update|drift|teardown|all>" }
    }
} finally {
    Pop-Location
}