# The per-drive size limit, maxUnitGB, in both directions.
#
# As a destination limit it keeps files over 20 GB off K:, a slow USB drive that
# cannot play them reliably. As a source rule it sends the oversized files already
# on K: out first, before smaller files use up the room.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
. (Lift-Functions -Script 'balance.ps1' -Names @('Get-Prop', 'Test-Oversized'))

$limited = [pscustomobject]@{ maxUnitGB = 20 }
$open = [pscustomobject]@{ sources = $true }

# ---- 1. the limit itself ----------------------------------------------------
Assert-True  '36 GB is over a 20 GB limit' (Test-Oversized -SizeBytes (36GB) -DriveCfg $limited)
Assert-False 'exactly 20 GB is allowed' (Test-Oversized -SizeBytes (20GB) -DriveCfg $limited)
Assert-False '5 GB is allowed' (Test-Oversized -SizeBytes (5GB) -DriveCfg $limited)
Assert-False 'no limit on the drive -> never oversized' (Test-Oversized -SizeBytes (90GB) -DriveCfg $open)

# ---- 2. the order of the queue ----------------------------------------------
# The two shipping lines are run as they are, not copied here.
$src = Get-SourceBetween -Script 'balance.ps1' -Start '$evictKey = {' -End '$oversizedLeft = 0'
Assert-True 'the ordering lines were found' ($null -ne $src)

$cfg = [pscustomobject]@{ drives = [pscustomobject]@{ 'C:' = $open; 'K:' = $limited; 'D:' = $open } }
$rank = @{ 'C:' = 0; 'K:' = 1; 'D:' = 2 }
$sizeKey = { [double]$_.Size }
$pool = @(
    [pscustomobject]@{ Name = 'D-big'; Drive = 'D:'; Size = 60GB }
    [pscustomobject]@{ Name = 'K-small'; Drive = 'K:'; Size = 2GB }
    [pscustomobject]@{ Name = 'K-70'; Drive = 'K:'; Size = 70GB }
    [pscustomobject]@{ Name = 'C-big'; Drive = 'C:'; Size = 40GB }
    [pscustomobject]@{ Name = 'K-36'; Drive = 'K:'; Size = 36GB }
    [pscustomobject]@{ Name = 'C-small'; Drive = 'C:'; Size = 1GB }
)
. ([scriptblock]::Create($src))
Assert-Equal 'oversized first, then the usual order' (($pool | ForEach-Object { $_.Name }) -join ' ') `
    'K-36 K-70 C-small C-big K-small D-big'

# ---- 3. the destination check uses the same function ------------------------
$loop = Get-SourceBetween -Script 'balance.ps1' -Start 'foreach ($snk in ($forward' -End 'if (-not $target)'
Assert-True 'a destination over its limit is passed over' `
    ($loop -match 'if \(Test-Oversized -SizeBytes \$u\.Size -DriveCfg \$snk\.Cfg\) \{ continue \}')

# ---- 4. the configured rule -------------------------------------------------
$cfgPath = Join-Path $script:TestRoot 'config.json'
if (-not (Test-Path -LiteralPath $cfgPath)) { $cfgPath = Join-Path $script:TestRoot 'config.example.json' }
$real = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
Assert-Equal 'K: takes nothing over 20 GB' (Get-Prop $real.drives.'K:' 'maxUnitGB') 20

Write-TestResult -Suite 'unit-size-limit'
