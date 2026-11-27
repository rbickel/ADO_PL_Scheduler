# Run locally with: pwsh -NoProfile -File .\tests\Scheduler.Tests.ps1
# All REST and CLI calls are mocked; this never queues Azure DevOps runs.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$yaml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\ado_pl_scheduler.yml') -Raw
$match = [regex]::Match($yaml, '(?ms)^      - pwsh: \|\r?\n(?<script>.*?)(?=^        displayName:)')
if (-not $match.Success) {
    throw 'Cannot locate the inline scheduler script.'
}
$scheduler = [scriptblock]::Create(($match.Groups['script'].Value -replace '(?m)^          ', ''))

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$lookbackParameter = [regex]::Match($yaml, '(?ms)^  - name: lookbackMinutes\r?\n(?<definition>.*?)(?=^  - name:|^[^ \t\r\n#]|\z)')
Assert-True ($lookbackParameter.Success) 'Missing lookbackMinutes pipeline parameter.'
Assert-True ($lookbackParameter.Groups['definition'].Value -match '(?m)^    type: number\r?$') 'Lookback parameter must be numeric.'
Assert-True ($lookbackParameter.Groups['definition'].Value -match '(?m)^    default: 1440\r?$') 'Lookback must default to 24 hours.'
Assert-True ($yaml -match '(?m)^          LOOKBACK_MINUTES: \$\{\{\s*parameters\.lookbackMinutes\s*\}\}\r?$') 'Lookback parameter must be passed to the script.'
Assert-True ($yaml -match "(?m)^  - cron: '0 1 \* \* \*'(?:[ \t]+#.*)?\r?$") 'Schedule must run daily at 01:00 UTC (02:00 CET).'

function Invoke-RestMethod {
    param($Uri, $Headers, $Method, $TimeoutSec, $ResponseHeadersVariable, $ContentType, $Body)
    Assert-True ($Headers.Authorization -eq 'Bearer local-test-token') 'Missing Bearer authorization.'
    $script:requests.Add($Uri)
    if ($Uri -match '/pushes\?') {
        Assert-True ($Uri -match 'searchCriteria.includeRefUpdates=true') 'Missing ref updates.'
        $from = [DateTimeOffset]::Parse([Uri]::UnescapeDataString([regex]::Match($Uri, 'fromDate=([^&]+)').Groups[1].Value))
        $to = [DateTimeOffset]::Parse([Uri]::UnescapeDataString([regex]::Match($Uri, 'toDate=([^&]+)').Groups[1].Value))
        $expectedMinutes = [double]::Parse($env:LOOKBACK_MINUTES, [Globalization.CultureInfo]::InvariantCulture)
        Assert-True ([Math]::Abs(($to - $from).TotalMinutes - $expectedMinutes) -lt 0.000001) "Window must span $expectedMinutes minutes."
        Assert-True ([Math]::Abs(([DateTimeOffset]::UtcNow - $to).TotalSeconds) -lt 30) 'Window must end at scan start.'
        $script:windows.Add("$from/$to")
        if ($script:scenario.StartsWith('filters')) {
            if ($Uri -match '\$skip=0(?:&|$)') {
                return @{ value = @(@{ refUpdates = @($script:filterBranches | ForEach-Object { @{ name = $_ } }) }) }
            }
            return @{ value = @() }
        }
        if ($script:scenario -eq 'empty' -or $Uri -match '\$skip=2(?:&|$)') {
            return @{ value = @() }
        }
        if ($Uri -match '\$skip=0(?:&|$)') {
            $updates = @(
                1..12 | ForEach-Object { @{ name = "refs/heads/feature/$_" } }
            ) + @(
                @{ name = 'refs/heads/feature/1' },
                @{ name = 'refs/heads/deleted' },
                @{ name = 'refs/tags/v1' },
                @{ name = 'refs/heads/Feature/1' }
            )
            return @{ value = @(@{ refUpdates = $updates }) }
        }
        if ($Uri -match '\$skip=1(?:&|$)') {
            return @{ value = @(@{ refUpdates = @(@{ name = 'refs/heads/feature/13' }) }) }
        }
        throw "Unexpected pushes offset: $Uri"
    }
    if ($Uri -match '/refs\?') {
        if ($script:scenario.StartsWith('filters')) {
            Set-Variable -Name $ResponseHeadersVariable -Value @{} -Scope 1
            return @{ value = @($script:filterBranches | ForEach-Object { @{ name = $_ } }) }
        }
        if ($Uri -match 'continuationToken=next%2Bpage') {
            Set-Variable -Name $ResponseHeadersVariable -Value @{} -Scope 1
            return @{ value = @(@{ name = 'refs/heads/feature/13' }, @{ name = 'refs/heads/Feature/1' }) }
        }
        Set-Variable -Name $ResponseHeadersVariable -Value @{ 'x-ms-continuationtoken' = @('next+page') } -Scope 1
        return @{ value = @(1..12 | ForEach-Object { @{ name = "refs/heads/feature/$_" } }) }
    }
    throw "Unexpected request: $Method $Uri"
}

function az {
    param([Parameter(ValueFromRemainingArguments)][string[]]$Arguments)
    Assert-True ($env:AZURE_DEVOPS_EXT_PAT -eq 'local-test-token') 'CLI token mapping is missing.'
    Assert-True ($Arguments[0] -eq 'pipelines' -and $Arguments[1] -eq 'run') 'Expected az pipelines run.'
    Assert-True ($Arguments[[Array]::IndexOf($Arguments, '--id') + 1] -eq '42') 'Wrong target pipeline ID.'
    Assert-True ($Arguments[[Array]::IndexOf($Arguments, '--organization') + 1] -eq $env:SYSTEM_COLLECTIONURI) 'Wrong organization.'
    Assert-True ($Arguments[[Array]::IndexOf($Arguments, '--project') + 1] -eq $env:SYSTEM_TEAMPROJECTID) 'Wrong project.'
    $branch = $Arguments[[Array]::IndexOf($Arguments, '--branch') + 1]
    $script:queued.Add($branch)
    Set-Variable -Name LASTEXITCODE -Value 0 -Scope 1
    if ($script:scenario -eq 'failure' -and $branch -ceq 'refs/heads/feature/1') {
        Set-Variable -Name LASTEXITCODE -Value 1 -Scope 1
        return
    }
    if ($script:scenario -eq 'missing-run-id' -and $branch -ceq 'refs/heads/feature/1') {
        return
    }
    return [string]$script:queued.Count
}

$environment = @{
    AZURE_DEVOPS_EXT_PAT = 'local-test-token'
    SYSTEM_COLLECTIONURI = 'https://dev.azure.com/test/'
    SYSTEM_TEAMPROJECTID = 'project-id'
    BUILD_REPOSITORY_ID = 'repository-id'
    SCHEDULER_PIPELINE_ID = '41'
    TARGET_PIPELINE_ID = '42'
    LOOKBACK_MINUTES = '1440'
    BRANCH_FILTERS = '["*"]'
}
$savedEnvironment = @{}
try {
    foreach ($name in $environment.Keys) {
        $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $environment[$name], 'Process')
    }
    foreach ($scenario in @('success', 'custom-lookback', 'fractional-lookback', 'zero-lookback', 'negative-lookback', 'nonfinite-lookback', 'invalid-lookback', 'missing-lookback', 'empty', 'failure', 'missing-run-id', 'recursive', 'invalid-id', 'missing-token', 'filters', 'filters-no-leading-slash', 'filters-no-match')) {
        $requests = [System.Collections.Generic.List[string]]::new()
        $queued = [System.Collections.Generic.List[string]]::new()
        $windows = [System.Collections.Generic.List[string]]::new()
        $env:TARGET_PIPELINE_ID = switch ($scenario) {
            'recursive' { '41' }
            'invalid-id' { '0' }
            default { '42' }
        }
        $env:LOOKBACK_MINUTES = switch ($scenario) {
            'custom-lookback' { '60' }
            'fractional-lookback' { '2.5' }
            'zero-lookback' { '0' }
            'negative-lookback' { '-5' }
            'nonfinite-lookback' { 'NaN' }
            'invalid-lookback' { 'invalid' }
            'missing-lookback' { '' }
            default { '1440' }
        }
        $env:AZURE_DEVOPS_EXT_PAT = if ($scenario -eq 'missing-token') { '' } else { 'local-test-token' }
        $filterBranches = @(
            'refs/heads/branch/123', 'refs/heads/bugs/456', 'refs/heads/fix/team/789',
            'refs/heads/main', 'refs/heads/feature/123', 'refs/heads/Branch/123',
            'refs/heads/bugsmith/123', 'refs/heads/fix-other/123', 'refs/tags/fix/123'
        )
        $env:BRANCH_FILTERS = switch ($scenario) {
            'filters' { '["/branch/*","/bugs/*","/fix/*","/fix/team/*"]' }
            'filters-no-leading-slash' { '["branch/*","bugs/*","fix/*"]' }
            'filters-no-match' { '["/unmatched/*"]' }
            default { '["*"]' }
        }
        $caught = $null
        try { & $scheduler }
        catch { $caught = $_ }
        if ($scenario -in @('recursive', 'invalid-id', 'missing-token', 'zero-lookback', 'negative-lookback', 'nonfinite-lookback', 'invalid-lookback', 'missing-lookback')) {
            Assert-True ($null -ne $caught) "$scenario should fail."
            Assert-True ($requests.Count -eq 0) "$scenario should fail before making requests."
            if ($scenario -like '*-lookback') {
                Assert-True ($caught.Exception.Message -eq 'Set lookbackMinutes to a positive number of minutes.') 'Invalid lookback must report a clear error.'
            }
        }
        elseif ($scenario -eq 'empty') {
            Assert-True ($null -eq $caught) "Empty window failed: $caught"
            Assert-True ($requests.Count -eq 1 -and $queued.Count -eq 0) 'Empty window should not queue runs.'
        }
        elseif ($scenario.StartsWith('filters')) {
            Assert-True ($null -eq $caught) "Filtering failed: $caught"
            if ($scenario -eq 'filters-no-match') {
                Assert-True ($queued.Count -eq 0 -and $requests.Count -eq 2) 'Unmatched branches should not be queued or trigger ref discovery.'
            }
            else {
                Assert-True ($queued.Count -eq 3) 'Only the three matching branches should be queued, once each.'
                foreach ($branch in $filterBranches[0..2]) {
                    Assert-True ($queued.Contains($branch)) "Missing matching branch: $branch"
                }
            }
        }
        else {
            Assert-True (($null -ne $caught) -eq ($scenario -in @('failure', 'missing-run-id'))) "Unexpected outcome for ${scenario}: $caught"
            if ($scenario -in @('failure', 'missing-run-id')) {
                Assert-True ($caught.Exception.Message -like '1 branch runs could not be queued.*') 'Queue failures must be aggregated explicitly.'
            }
            Assert-True ($queued.Count -eq 14) 'Must attempt all 14 distinct existing branches, exceeding 10.'
            Assert-True (($queued | Select-Object -CaseInsensitive:$false -Unique).Count -eq 14) 'Branches must be deduplicated case-sensitively.'
            Assert-True (-not $queued.Contains('refs/heads/deleted')) 'Deleted branches must be skipped.'
            Assert-True (-not $queued.Contains('refs/tags/v1')) 'Tags must not be queued.'
            Assert-True (@($windows | Select-Object -Unique).Count -eq 1) 'Pagination must use a stable time window.'
        }
        Write-Host "PASS: $scenario"
    }
}
finally {
    foreach ($name in $savedEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process')
    }
}
