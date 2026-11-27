# Watches victory.exe and force-stops it before it starves the PC of RAM or video memory, so that the
# desktop (and Chrome Remote Desktop) stays responsive.
#
#   powershell -ExecutionPolicy Bypass -File scripts\laptop\guard.ps1   (play-laptop.ps1 starts it for you)
#
# It waits for victory.exe to start, checks every second, and stops it when a limit stays crossed for
# -Seconds checks in a row (or at once below the hard RAM floor). It exits when the game exits.
# Every check that crosses a limit, and every stop, goes to guard.log beside this script.
param(
    # Stop when Windows has less than this much RAM available (MB), for -Seconds checks in a row. (1,500 stopped
    # the game 4 s into its start on this 16 GB laptop, which begins with about 2.5 GB free.)
    [int]$MinFreeRamMB = 500,
    # Stop below this (MB) for -HardFloorSeconds checks in a row: the PC is about to page everything, the
    # remote session included. (400 MB at once stopped the game 11 s into a start, on a brief dip to 325 MB
    # while it took 3 GB; Windows pages others out to cover such a dip.)
    [int]$HardFloorRamMB = 200,
    [int]$HardFloorSeconds = 3,
    # Stop when the commit charge (RAM + page file promised) passes this share of the limit (percent). At 100 %
    # other programs' allocations fail, Chrome Remote Desktop's included.
    [int]$MaxCommitPercent = 95,
    # Stop when the NVIDIA card's memory in use passes this share of the total (percent). 88 % of 8,151 MB is
    # about 7.2 GB: the card's budget for the game was 7,042 MB, and its device was removed at about 7.3 GB.
    [int]$MaxVramPercent = 88,
    # How many one-second checks in a row a limit must be crossed before the game is stopped.
    [int]$Seconds = 10,
    # How long to wait for victory.exe to appear (the launcher may be building first).
    [int]$WaitMinutes = 15,
    [string]$Process = 'victory'
)
$ErrorActionPreference = 'Continue'
$log = Join-Path $PSScriptRoot 'guard.log'
function Write-Log([string]$Text) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Text
    Add-Content -LiteralPath $log -Value $line
    Write-Host $line
}
# Run ahead of the game so the checks still happen when the PC is short of memory.
try { (Get-Process -Id $PID).PriorityClass = 'High' } catch {}

$available = New-Object Diagnostics.PerformanceCounter('Memory', 'Available MBytes')
# For the log only: RAM waiting to be written to the page file (not yet available again), and the game's RAM
# shared with the graphics card (outside its working set and its ceiling).
$modified = New-Object Diagnostics.PerformanceCounter('Memory', 'Modified Page List Bytes')
$committed = New-Object Diagnostics.PerformanceCounter('Memory', '% Committed Bytes In Use')
# Video memory: nvidia-smi is asked once, with a time limit (it can block while the card is busy), for the
# card's total. Which adapter to watch is the one holding most of the game's own video memory (Windows' per-
# process GPU counters), found once the game has some there; that adapter's counter is then read every second,
# which never waits on the card.
function Invoke-Smi {
    $smi = (Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue).Source
    if (-not $smi) { return $null }
    $p = New-Object Diagnostics.Process
    $p.StartInfo.FileName = $smi
    $p.StartInfo.Arguments = '--query-gpu=memory.used,memory.total --format=csv,noheader,nounits'
    $p.StartInfo.UseShellExecute = $false; $p.StartInfo.RedirectStandardOutput = $true; $p.StartInfo.CreateNoWindow = $true
    [void]$p.Start()
    $read = $p.StandardOutput.ReadToEndAsync()
    if (-not $p.WaitForExit(5000)) { try { $p.Kill() } catch {}; return $null }
    if ($read.Result -match '^\s*(\d+)\s*,\s*(\d+)') { return @{ Used = [int]$Matches[1]; Total = [int]$Matches[2] } }
    $null
}
$vramCounter = $null; $vramTotal = 0
$card = Invoke-Smi
if ($card) { $vramTotal = $card.Total }
else { Write-Log 'nvidia-smi gave nothing: video memory is not watched, only RAM.' }

# The adapter (luid_..._phys_N) where the game process holds the most dedicated video memory, if 64 MB or more.
function Find-GameAdapter([int]$GameId) {
    $best = $null; $most = 64MB
    foreach ($name in (New-Object Diagnostics.PerformanceCounterCategory('GPU Process Memory')).GetInstanceNames()) {
        if ($name -notmatch "^pid_${GameId}_(luid_.+)$") { continue }
        try { $used = (New-Object Diagnostics.PerformanceCounter('GPU Process Memory', 'Dedicated Usage', $name)).NextValue() }
        catch { continue }
        if ($used -ge $most) { $most = $used; $best = $Matches[1] }
    }
    $best
}

function Get-Vram {
    if (-not $vramTotal) { return $null }
    if (-not $vramCounter) {
        $adapter = Find-GameAdapter $game.Id
        if (-not $adapter) { return $null }
        $script:vramCounter = New-Object Diagnostics.PerformanceCounter('GPU Adapter Memory', 'Dedicated Usage', $adapter)
        Write-Log "video memory: watching $adapter (the game's adapter), $vramTotal MB in all"
    }
    @{ Used = [int]($vramCounter.NextValue() / 1MB); Total = $vramTotal }
}

Write-Log ("guard started: RAM free >= $MinFreeRamMB MB (hard floor $HardFloorRamMB MB for $HardFloorSeconds s), commit <= $MaxCommitPercent %, " +
    "VRAM <= $MaxVramPercent %, $Seconds s in a row")
$deadline = (Get-Date).AddMinutes($WaitMinutes)
$game = $null
while (-not $game) {
    $game = Get-Process -Name $Process -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($game) { break }
    if ((Get-Date) -gt $deadline) { Write-Log "no $Process.exe within $WaitMinutes min; guard ends."; return }
    Start-Sleep -Milliseconds 500
}
Write-Log "watching $Process.exe (pid $($game.Id))"

$strikes = 0
$floorStrikes = 0
$tick = 0
while (-not $game.HasExited) {
    $free = [int]$available.NextValue()
    $commit = [math]::Round($committed.NextValue(), 1)
    $vram = Get-Vram
    $vramPct = if ($vram) { [math]::Round(100 * $vram.Used / $vram.Total, 1) } else { 0 }
    $game.Refresh()
    $gameMB = [int]($game.WorkingSet64 / 1MB)
    $modifiedMB = [int]($modified.NextValue() / 1MB)
    $sharedMB = 0
    try {
        foreach ($name in (New-Object Diagnostics.PerformanceCounterCategory('GPU Process Memory')).GetInstanceNames()) {
            if ($name -like "pid_$($game.Id)_*") {
                $sharedMB += [int]((New-Object Diagnostics.PerformanceCounter('GPU Process Memory', 'Shared Usage', $name)).NextValue() / 1MB)
            }
        }
    } catch {}
    $state = "RAM free $free MB, commit $commit %, VRAM $(if ($vram) { "$($vram.Used)/$($vram.Total) MB ($vramPct %)" } else { 'n/a' }), " +
        "game $gameMB MB + $sharedMB MB shared with the card, waiting for the page file $modifiedMB MB"

    $reasons = @()
    if ($free -lt $MinFreeRamMB) { $reasons += "RAM free $free MB < $MinFreeRamMB" }
    if ($commit -gt $MaxCommitPercent) { $reasons += "commit $commit % > $MaxCommitPercent" }
    if ($vram -and $vramPct -gt $MaxVramPercent) { $reasons += "VRAM $vramPct % > $MaxVramPercent" }

    if ($reasons) { $strikes++; Write-Log "over a limit ($strikes/$Seconds): $($reasons -join '; ') | $state" }
    else { $strikes = 0 }
    if (($tick++ % 10) -eq 0) { Write-Log "ok | $state" }

    if ($free -lt $HardFloorRamMB) { $floorStrikes++; $reasons += "RAM free $free MB < hard floor $HardFloorRamMB ($floorStrikes/$HardFloorSeconds)" }
    else { $floorStrikes = 0 }
    if ($floorStrikes -ge $HardFloorSeconds -or $strikes -ge $Seconds) {
        Write-Log "STOPPING $Process.exe (pid $($game.Id)): $($reasons -join '; ') | $state"
        try { Stop-Process -Id $game.Id -Force -ErrorAction Stop } catch { Write-Log "could not stop it: $($_.Exception.Message)" }
        Get-Process -Name $Process -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        break
    }
    Start-Sleep -Seconds 1
}
Write-Log "$Process.exe has ended; guard ends."
