# Restrict SQL backup folders to Administrators, SYSTEM and the SQL Server / SQL Agent
# services, so other local users can neither read backups nor plant files in them.
# Run as admin on the SQL VM (Azure Run Command runs as SYSTEM). Saves the old ACLs first
# to C:\ProgramData\qci-acl-backup; undo with:  icacls <parent folder> /restore <saved file>
$ErrorActionPreference = 'Stop'
$paths = switch ($env:COMPUTERNAME) {
    'GRQCISQL01'      { @('K:\MSSQL\Backup') }
    'LAMMESSQLSERVER' { @('K:\SQLBackup') }   # K:\MSSQL\Backup there already had no Users access
    'LAMMESPLAYERSQL' { @('K:\MSSQL\Backup') }
    default           { @() }
}
if (-not $paths) { throw ('No backup folders defined for ' + $env:COMPUTERNAME) }

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$saveDir = 'C:\ProgramData\qci-acl-backup'
if ((Test-Path -LiteralPath $saveDir) -and ((Get-Item -LiteralPath $saveDir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw ($saveDir + ' is a junction/link; nothing changed')
}
New-Item -ItemType Directory -Force $saveDir | Out-Null
# Users may create folders in ProgramData: make the save folder admins/SYSTEM only before writing to it.
icacls $saveDir /setowner '*S-1-5-32-544' /q | Out-Null
if ($LASTEXITCODE) { throw ('Could not take ownership of ' + $saveDir + '; nothing changed') }
icacls $saveDir /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' /q | Out-Null
if ($LASTEXITCODE) { throw ('Could not restrict ' + $saveDir + '; nothing changed') }
foreach ($p in $paths) {
    New-Item -ItemType Directory -Force $p | Out-Null   # LammesPlayerSQL had no backup folder yet
    # Users may create folders on K:, so the path or a parent could be a planted junction: refuse those.
    for ($x = Get-Item -LiteralPath $p -Force; $x; $x = $x.Parent) {
        if ($x.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw ($x.FullName + ' is a junction/link; nothing changed') }
    }
    icacls $p /setowner '*S-1-5-32-544' /q | Out-Null
    if ($LASTEXITCODE) { throw ('Could not take ownership of ' + $p + '; nothing changed') }
    $save = Join-Path $saveDir (($p -replace '[:\\]', '_') + '_' + $stamp + '.acl')
    icacls $p /save $save /t /c /q | Out-Null
    if ($LASTEXITCODE) { throw ('Could not save the ACL of ' + $p + '; nothing changed') }
    'Saved old ACL of ' + $p + ' to ' + $save

    # Drop inherited entries (Users, CREATOR OWNER); children re-inherit only these.
    icacls $p /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' `
        'NT SERVICE\MSSQLSERVER:(OI)(CI)M' 'NT SERVICE\SQLSERVERAGENT:(OI)(CI)M' /q
    if ($LASTEXITCODE) { throw ('icacls failed on ' + $p) }
    icacls $p | Select-Object -SkipLast 2
}
