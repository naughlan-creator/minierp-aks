param(
    [string]$Api = "http://localhost:8080",
    [string]$Out,        # save this report as JSON (e.g. a "before" snapshot)
    [string]$Baseline    # compare against a previously saved report
)
$ErrorActionPreference = 'Stop'

$report = Invoke-RestMethod "$Api/verify"

if ($Out) {
    New-Item -ItemType Directory -Force -Path (Split-Path $Out -Parent) | Out-Null
    $report | ConvertTo-Json -Depth 6 | Set-Content -Path $Out -Encoding utf8
    Write-Host "Saved report to $Out"
}

$colour = if ($report.ok) { 'Green' } else { 'Red' }
Write-Host ("Tenant {0}  ok={1}  fingerprint={2}" -f $report.tenant, $report.ok, $report.fingerprint) -ForegroundColor $colour
$report.counts | Format-List | Out-Host

if ($report.invariantViolations.Count) {
    Write-Host "Invariant violations:" -ForegroundColor Red
    $report.invariantViolations | Out-Host
}
foreach ($k in 'missing', 'hashMismatch', 'orphans') {
    $v = @($report.documents.$k)
    if ($v.Count) {
        Write-Host "Documents ${k} ($($v.Count)):" -ForegroundColor Yellow
        $v | Out-Host
    }
}

$failed = -not $report.ok
if ($Baseline) {
    $base = Get-Content $Baseline -Raw | ConvertFrom-Json
    $diffs = foreach ($p in $base.counts.PSObject.Properties) {
        $now = $report.counts.($p.Name)
        if ($now -ne $p.Value) { "  {0}: {1} -> {2}" -f $p.Name, $p.Value, $now }
    }
    if ($base.fingerprint -eq $report.fingerprint) {
        Write-Host "MATCHES baseline ($Baseline)" -ForegroundColor Green
    } else {
        Write-Host "DIFFERS from baseline ($Baseline)" -ForegroundColor Red
        if ($diffs) { $diffs | Out-Host } else { Write-Host "  (counts equal; content differs)" }
        $failed = $true
    }
}

if ($failed) { exit 1 } else { exit 0 }