param(
    [string]$Api = "http://localhost:8080",
    [int]$Orders = 200,
    [int]$Seed = 42
)
$ErrorActionPreference = 'Stop'
$rng = [System.Random]::new($Seed)   # same seed -> same sequence of choices

function Invoke-Post([string]$Path, $Body) {
    $json = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 5 } else { $null }
    Invoke-RestMethod "$Api$Path" -Method Post -ContentType 'application/json' -Body $json
}

function Get-StatusCode($ErrorRecord) {
    if ($ErrorRecord.Exception.Response) { [int]$ErrorRecord.Exception.Response.StatusCode } else { 0 }
}

# --- Stock catalogue ---
$items = foreach ($i in 1..20) {
    @{
        sku         = 'SEED-{0:D3}' -f $i
        description = "Seed item $i"
        unitPrice   = [math]::Round(1 + $rng.NextDouble() * 99, 2)
        qtyOnHand   = $rng.Next(200, 2000)
    }
}
foreach ($item in $items) {
    try { Invoke-Post '/stock' $item | Out-Null }
    catch { if ((Get-StatusCode $_) -ne 409) { throw } }   # already exists -> fine
}
Write-Host "Stock: $($items.Count) items ensured"

# --- Orders: ~60% invoiced, ~10% cancelled, ~30% left open ---
$stats = [ordered]@{ created = 0; invoiced = 0; cancelled = 0; open = 0; rejected = 0 }
$skus = @($items | ForEach-Object { $_.sku })

for ($n = 1; $n -le $Orders; $n++) {
    $lineCount = $rng.Next(1, 5)
    $chosen = @($skus | Sort-Object { $rng.Next() } | Select-Object -First $lineCount)
    $lines = @($chosen | ForEach-Object { @{ sku = $_; quantity = $rng.Next(1, 21) } })
    $customer = 'C{0:D4}' -f $rng.Next(1, 41)

    try { $order = Invoke-Post '/orders' @{ customerCode = $customer; lines = $lines } }
    catch {
        if ((Get-StatusCode $_) -eq 409) { $stats.rejected++; continue }   # not enough stock
        throw
    }
    $stats.created++

    $roll = $rng.Next(100)
    if ($roll -lt 60)     { Invoke-Post "/orders/$($order.orderNumber)/invoice" $null | Out-Null; $stats.invoiced++ }
    elseif ($roll -lt 70) { Invoke-Post "/orders/$($order.orderNumber)/cancel"  $null | Out-Null; $stats.cancelled++ }
    else                  { $stats.open++ }

    if ($n % 25 -eq 0) { Write-Host "  $n / $Orders" }
}

[pscustomobject]$stats | Format-List