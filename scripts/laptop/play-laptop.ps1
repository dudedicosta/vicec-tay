# Starts your own copy of the title on a 16 GB RAM / 8 GB NVIDIA laptop, with the memory guard beside it.
#
#   .\scripts\laptop\play-laptop.ps1 -Exe 'D:\MyDump\game_scarlett_master.exe'
#   ... -Fps 20          another frame rate cap (10 to 60; 15 by default)
#   ... -Quality         Series X profile at 1080p upscaled to 1440p instead of Series S (slower, sharper)
#   ... -Diag            the diagnostics build (target\diag): slower, its log has the full memory breakdown
#   ... -More @{...}     extra VICTORY_ switches, passed to the launcher
#
# Measured on: Ryzen 9 9955HX, GeForce RTX 5060 Laptop GPU (8 GB), 16 GB of RAM (15.3 GB usable), Windows 11,
# a 32-48 GB page file. See "16 GB RAM / 8 GB laptop" in README.md for what each setting does and why.
#
# Before the first start: set the page file to at least 32 GB (README.md), build with
# `cargo build --release --locked -p victory`, and point VICTORY_CONFIG or victory.toml at your files.
param(
    [Parameter(Mandatory)][string]$Exe,
    [switch]$Quality,
    # Frames a second the game is held to (and told to run at): 15 keeps the pace even on this laptop, where the
    # world ran at 3-16 uncapped. 30 is the game's own rate.
    [ValidateRange(10, 60)][int]$Fps = 15,
    [switch]$Diag,
    [hashtable]$More = @{}
)

# The guard, in its own minimized window, so it keeps running whatever happens to this one.
Start-Process powershell.exe -WindowStyle Minimized -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'guard.ps1'))

$switches = @{
    # Textures to 60 % of the card's budget: at 75 % the card went over its 7,042 MB budget in the world load
    # (textures in place plus 1.9 GB of render targets) and the device was removed.
    VICTORY_TEXTURE_ROOM_PERCENT = '60'
    # Game files read past Windows' file cache, which would otherwise hold gigabytes of RAM.
    VICTORY_DSTORAGE_IO = 'direct'
    # Title buffers used in place in the game's own memory, not copied.
    VICTORY_INPLACE = '2'
    VICTORY_WINDOW_KB = '64'; VICTORY_WINDOW_TAILS = '1'; VICTORY_WINDOWS_BAR_MB = '3072'
    # Copies of title buffers on the card: up to 2048 MB. A copy past this limit is kept in the PC's RAM as
    # memory shared with the card (crates/victory-gpu/src/shadow.rs, card_for). At 256 that put 3.9 GB of them
    # in RAM in two minutes; at 2048 the world ran at 3-16 fps uncapped instead of 1-2.
    VICTORY_CARD_BUFFERS_MB = '2048'
    # Texture levels given card memory only as they are written.
    VICTORY_LEVELS_ON_DEMAND = '1'
    # The fork's estimate of the light the title ray traces, at all of it instead of 0.8: places the sun does
    # not reach are less dark, for next to no frame time.
    VICTORY_AMBIENT = '1'
}
# A ceiling on the game's working set (RAM - 11.6 GB, at least 3 GB): past it Windows trims the game's own pages,
# not the desktop's (crates/victory-loader/src/working_set.rs, ported from Vice-Tay).
$ramMB = [int64]((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1MB)
$switches.VICTORY_WORKING_SET_MB = [string][math]::Max(3072, $ramMB - 11624)
foreach ($k in $More.Keys) { $switches[$k] = $More[$k] }

# Series S, DLSS Performance, frame generation not loaded (it holds 1.5-2 GB of an 8 GB card).
$launch = @{ Exe = $Exe; Fps = $Fps; NoFrameGenReady = $true; More = $switches }
if ($Quality) { $launch.Res = '1080to1440'; $launch.Dlss = 'quality' }
else { $launch.SeriesS = $true; $launch.Dlss = 'performance' }
if ($Diag) { $launch.Build = 'diag' }
& (Join-Path $PSScriptRoot '..\play-foxhound.ps1') @launch
