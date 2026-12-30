<#
.SYNOPSIS
  Install the built cheta MSI, check what a user sees, then remove it.

.DESCRIPTION
  For a throwaway Windows machine (the msi CI job), run as administrator. It
  installs the MSI silently and checks:
  - Apps and features lists cheta (an uninstall entry named cheta, with
    its version and the uninstall command);
  - the Start menu entry "cheta" points at cheta.cmd in the install folder;
  - the installed files are there, and the installed brain imports, with the
    parts of pywin32 that mcp uses;
  - bin\ is on the machine PATH, and cheta.exe, cheta-brain.cmd and cheta-windows.exe
    found by name there are the installed ones;
  - removing it takes away the entry, the Start menu entry, the folder and the
    PATH entry.
  Both msiexec logs are written next to the MSI.

.EXAMPLE
  pwsh clients/windows/packaging/check-msi.ps1 -Msi clients/windows/packaging/out/cheta-0.3.1-x64.msi
#>
param(
  [Parameter(Mandatory = $true)] [string] $Msi,
  # Default: the version in the file name build-msi.ps1 gives it.
  [string] $Version = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$Msi = (Resolve-Path -LiteralPath $Msi).Path
if (-not $Version) {
  if ((Split-Path -Leaf $Msi) -notmatch '^cheta-(\d+\.\d+\.\d+)-x64\.msi$') { throw "pass -Version: no version in the file name $Msi" }
  $Version = $Matches[1]
}
$Logs = Split-Path -Parent $Msi
$InstallDir = Join-Path $env:ProgramFiles "cheta"
$Shortcut = Join-Path $env:ProgramData "Microsoft\Windows\Start Menu\Programs\cheta.lnk"
$UninstallKeys = @(
  "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
  "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
)

function Get-AppsEntry {
  @(Get-ItemProperty -Path $UninstallKeys -ErrorAction SilentlyContinue |
    Where-Object { $_.PSObject.Properties["DisplayName"] -and $_.DisplayName -ceq "cheta" })
}

function Invoke-Msiexec([string[]] $Arguments) {
  $p = Start-Process -FilePath "msiexec.exe" -ArgumentList $Arguments -Wait -PassThru
  # 3010: done, a restart is needed to finish; 1641: done, a restart was started.
  if ($p.ExitCode -notin @(0, 3010, 1641)) { throw "msiexec $($Arguments -join ' ') exited with $($p.ExitCode)" }
}

if (Get-AppsEntry) { throw "cheta is already installed on this machine; this check needs a clean one" }

Write-Host "install"
Invoke-Msiexec @("/i", "`"$Msi`"", "/qn", "/norestart", "/l*v", "`"$(Join-Path $Logs 'install.log')`"")

$Entry = @(Get-AppsEntry)
if ($Entry.Count -ne 1) { throw "Apps and features: expected one cheta entry, found $($Entry.Count)" }
$Entry = $Entry[0]
if ($Entry.DisplayVersion -ne $Version) { throw "Apps and features: version $($Entry.DisplayVersion), expected $Version" }
if ($Entry.Publisher -ne "cheta") { throw "Apps and features: publisher '$($Entry.Publisher)'" }
if (-not ($Entry.UninstallString -match "MsiExec\.exe")) { throw "Apps and features: no uninstall command ($($Entry.UninstallString))" }
Write-Host "Apps and features: $($Entry.DisplayName) $($Entry.DisplayVersion)"

foreach ($f in @("cheta.cmd", "cheta-brain.cmd", "bin\cheta.exe", "bin\cheta-brain.cmd", "bin\cheta-windows.exe", "brain\python\python.exe", "LICENSE.txt")) {
  if (-not (Test-Path -LiteralPath (Join-Path $InstallDir $f))) { throw "missing after install: $f" }
}

# What a user types in a new CMD window finds both commands on PATH (public
# #1105: cheta-brain.cmd was only in the install folder, not on PATH). A new
# terminal reads PATH from the registry; this process still has the old one.
# The installer adds bin\ to the machine PATH (System="yes"), and the
# uninstall takes it away again (public #1131).
function Get-MachinePathEntries {
  @(([Environment]::GetEnvironmentVariable("Path", "Machine") + "") -split ";" |
    Where-Object { $_ } | ForEach-Object { $_.TrimEnd("\") })
}
$BinDir = Join-Path $InstallDir "bin"
if ((Get-MachinePathEntries) -notcontains $BinDir) { throw "machine PATH is missing $BinDir" }
# cmd.exe and where.exe look in the current folder before PATH: run from one
# with no launcher in it, so only the installed copy can answer (public #1131).
Push-Location -LiteralPath $env:TEMP
$OldPath = $env:Path
$env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
try {
  foreach ($Name in @("cheta.exe", "cheta-brain.cmd", "cheta-windows.exe")) {
    $Found = @(& where.exe $Name 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $Found) { throw "$Name is not on PATH after install" }
    $Want = Join-Path $BinDir $Name
    if ($Found[0].Trim() -ne $Want) { throw "$Name resolves to '$($Found[0])', expected '$Want'" }
    Write-Host "on PATH: $Name -> $($Found[0])"
  }
  # By name, through the bin\ launcher, to the brain: it answers --help.
  $Help = & cmd.exe /d /c "cheta-brain.cmd --help" | Out-String
  if ($LASTEXITCODE -ne 0 -or $Help -notmatch "usage") { throw "cheta-brain.cmd --help by name failed: $Help" }
  Write-Host "cheta-brain.cmd by name: starts the brain"
  # cheta by name is the command line (public #2555): --help prints its
  # usage instead of asking for a task.
  $Usage = & cmd.exe /d /c "cheta --help" | Out-String
  if ($LASTEXITCODE -ne 0 -or $Usage -notmatch "usage" -or $Usage -match "What should cheta do") { throw "cheta --help by name failed: $Usage" }
  # Each argument arrives as typed, and nothing in it runs as a command: from
  # cmd.exe, from PowerShell and from a program's argument list. argparse
  # names the extra argument back ("unrecognized arguments: a&echo PWNED",
  # exit 2), so the brain never starts. A launcher that let cmd.exe parse the
  # arguments again would print PWNED on a line of its own.
  # Each caller gets its command line exactly as written here (no PowerShell
  # quoting in between), with this PATH, and both output streams are read.
  function Invoke-CommandLine([string] $Exe, [string] $Line) {
    $Start = New-Object System.Diagnostics.ProcessStartInfo $Exe, $Line
    $Start.UseShellExecute = $false
    $Start.RedirectStandardOutput = $true
    $Start.RedirectStandardError = $true
    $Run = [System.Diagnostics.Process]::Start($Start)
    $Err = $Run.StandardError.ReadToEndAsync()
    $Said = $Run.StandardOutput.ReadToEnd() + $Err.Result
    $Run.WaitForExit()
    $Said
  }
  $Arg = "a&echo PWNED"
  $BundledPython = Join-Path $InstallDir "brain\python\python.exe"
  $Tried = [ordered]@{
    "cmd.exe" = @("cmd.exe", '/d /c cheta run "a&echo PWNED"')
    "PowerShell" = @("powershell.exe", "-NoProfile -NonInteractive -Command cheta run 'a&echo PWNED'")
    "an argument list" = @($BundledPython, '-I -B -c "import subprocess; r = subprocess.run([''cheta'', ''run'', ''a&echo PWNED''], capture_output=True, text=True); print(r.returncode, r.stdout + r.stderr)"')
  }
  foreach ($Way in $Tried.Keys) {
    $Said = Invoke-CommandLine $Tried[$Way][0] $Tried[$Way][1]
    if ($Said -match "(?m)^\s*PWNED\s*$") { throw "cheta from $($Way): part of an argument ran as a command: $Said" }
    if (-not $Said.Contains("unrecognized arguments: $Arg")) { throw "cheta from $($Way): the argument did not arrive whole: $Said" }
    Write-Host "cheta from $($Way): '$Arg' arrives whole, nothing else runs"
  }
} finally {
  $env:Path = $OldPath
  Pop-Location
}
# The launchers keep CRLF line ends (cmd can miss a goto label in LF-only files).
$Launcher = [IO.File]::ReadAllText((Join-Path $InstallDir "cheta.cmd"))
if ($Launcher -match "[^\r]`n") { throw "cheta.cmd was installed with LF-only line ends" }

if (-not (Test-Path -LiteralPath $Shortcut)) { throw "no Start menu entry at $Shortcut" }
$Link = (New-Object -ComObject WScript.Shell).CreateShortcut($Shortcut)
$Want = Join-Path $InstallDir "cheta.cmd"
if ($Link.TargetPath -ne $Want) { throw "the Start menu entry points at '$($Link.TargetPath)', expected '$Want'" }
Write-Host "Start menu: cheta -> $($Link.TargetPath)"

$Python = Join-Path $InstallDir "brain\python\python.exe"
& $Python -I -B -c "import cheta.cli, pywintypes, win32api, win32con, win32job, mcp.os.win32.utilities; print('installed brain imports')"
if ($LASTEXITCODE -ne 0) { throw "the installed brain does not import" }

Write-Host "uninstall"
Invoke-Msiexec @("/x", "`"$Msi`"", "/qn", "/norestart", "/l*v", "`"$(Join-Path $Logs 'uninstall.log')`"")
if (Get-AppsEntry) { throw "Apps and features still lists cheta after uninstall" }
if (Test-Path -LiteralPath $Shortcut) { throw "the Start menu entry is still there after uninstall" }
if (Test-Path -LiteralPath $InstallDir) { throw "$InstallDir is still there after uninstall" }
if ((Get-MachinePathEntries) -contains $BinDir) { throw "machine PATH still has $BinDir after uninstall" }
Write-Host "install check: PASS"
