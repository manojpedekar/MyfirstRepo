<#
.SYNOPSIS
    Collects the list of SMB shares from one or more file servers and, for each share,
    the list of first-level (one level down) subfolders.

.DESCRIPTION
    Get-ShareFolderInventory_v1.ps1 is a pre-migration discovery tool. For every target
    server it:

        1. Enumerates disk shares via WMI Win32_Share (works on Windows Server 2008 R2
           / PowerShell 2.0, which has no Get-SmbShare).
        2. For each share, lists only the immediate (depth-1, non-recursive) subfolders
           under the share root, enumerated through the share UNC path so share + NTFS
           permissions are honored.

    It produces one flat CSV with a row per (server, share, first-level folder), plus a
    row per share that has no subfolders (Folder = '<none>') and a marker row when a
    server or share cannot be read (Note explains why) so gaps are visible, not silent.

    SCOPE / SERVER-NAME ATTRIBUTION (per repository standard)
        This is MULTI-SERVER scope (it targets several servers), so the server name is
        NOT put in the output file name; instead every row carries a ServerName column.
        The run log is a single appending file, Get-ShareFolderInventory.log.

    COMPATIBILITY
        Written to run on Windows PowerShell 2.0+ (Windows Server 2008 R2) as well as
        modern hosts: uses WMI (not Get-SmbShare), New-Object PSObject (not [PSCustomObject]),
        and a single Export-Csv at the end (not -Append). Can be run from a central admin
        box against remote servers, or directly on a server against itself.

.PARAMETER ComputerName
    One or more target file servers. Defaults to the local computer.

.PARAMETER IncludeHidden
    Include administrator-created hidden shares (names ending in '$'). Built-in admin
    shares (C$, ADMIN$, IPC$, print$) are always excluded. Default: hidden shares skipped.

.PARAMETER Credential
    Optional credential for both the WMI query and the UNC folder enumeration. If omitted,
    the current user's integrated authentication is used.

.PARAMETER OutputDir
    Directory for the report CSV and the run log. Default C:\temp. Created if missing.

.EXAMPLE
    .\Get-ShareFolderInventory_v1.ps1 -ComputerName SRV01,SRV02,SRV03,SRV04

.EXAMPLE
    .\Get-ShareFolderInventory_v1.ps1 -ComputerName SRV01,SRV02,SRV03,SRV04 -IncludeHidden -Credential (Get-Credential)
#>

[CmdletBinding()]
param(
    [string[]]$ComputerName = @($env:COMPUTERNAME),

    [switch]$IncludeHidden,

    [System.Management.Automation.PSCredential]$Credential,

    [string]$OutputDir = 'C:\temp'
)

$ErrorActionPreference = 'Stop'

#region --------------------------------------------------------------- Logging / setup

$script:RunStamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$script:LogFile  = $null

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'WARN'  { Write-Warning $Message }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        default { Write-Host $line }
    }
    if ($script:LogFile) {
        try { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 }
        catch { Write-Warning "Could not write to log file '$script:LogFile': $_" }
    }
}

function Initialize-OutputDir {
    param([string]$Dir)
    if (-not (Test-Path -LiteralPath $Dir)) {
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    }
    # Multi-server scope: single appending log, no server name in the file name
    # (attribution lives in the ServerName column of the report).
    $script:LogFile = Join-Path $Dir 'Get-ShareFolderInventory.log'
}

# Emit one inventory record. Kept PS 2.0-safe (New-Object + ordered Add-Member).
function New-InventoryRecord {
    param(
        [string]$ServerName,
        [string]$ShareName,
        [string]$SharePath,     # local path on the server (from Win32_Share.Path)
        [string]$ShareUnc,      # \\server\share
        [string]$Folder,        # first-level subfolder name, '<none>', or '' on error
        [string]$FolderUnc,
        [string]$LastWriteTime,
        [string]$Note
    )
    $o = New-Object PSObject
    $o | Add-Member -MemberType NoteProperty -Name ServerName    -Value $ServerName
    $o | Add-Member -MemberType NoteProperty -Name ShareName     -Value $ShareName
    $o | Add-Member -MemberType NoteProperty -Name SharePath     -Value $SharePath
    $o | Add-Member -MemberType NoteProperty -Name ShareUNC      -Value $ShareUnc
    $o | Add-Member -MemberType NoteProperty -Name Folder        -Value $Folder
    $o | Add-Member -MemberType NoteProperty -Name FolderUNC     -Value $FolderUnc
    $o | Add-Member -MemberType NoteProperty -Name LastWriteTime -Value $LastWriteTime
    $o | Add-Member -MemberType NoteProperty -Name Note          -Value $Note
    $o
}

#endregion

#region --------------------------------------------------------------- Collection

function Get-ServerShare {
    <#
        Returns Win32_Share disk shares for one server, excluding built-in admin shares
        and (unless -IncludeHidden) other hidden ($-suffixed) shares.
    #>
    param([string]$Server)

    $wmiParams = @{
        Class        = 'Win32_Share'
        ComputerName = $Server
        # Type 0 = Disk Drive. Excludes print queues, IPC, and admin device shares.
        Filter       = 'Type = 0'
        ErrorAction  = 'Stop'
    }
    if ($Credential) { $wmiParams['Credential'] = $Credential }

    $shares = Get-WmiObject @wmiParams

    $builtIn = @('ADMIN$', 'IPC$', 'PRINT$', 'C$', 'D$', 'E$', 'F$', 'G$')
    $shares | Where-Object {
        $name = $_.Name
        if ($builtIn -contains $name.ToUpper()) { return $false }
        if (-not $IncludeHidden -and $name.EndsWith('$')) { return $false }
        $true
    }
}

function Get-ShareFirstLevelFolder {
    <#
        Lists immediate (depth-1) subdirectories under a share UNC, non-recursive.
        Uses a temporary PSDrive when a credential is supplied so UNC auth works on PS 2.0.
    #>
    param([string]$ShareUnc)

    $useDrive = $false
    $driveName = $null
    $root = $ShareUnc

    try {
        if ($Credential) {
            $driveName = 'SFI' + ([Math]::Abs($ShareUnc.GetHashCode()) % 100000)
            New-PSDrive -Name $driveName -PSProvider FileSystem -Root $ShareUnc -Credential $Credential -ErrorAction Stop | Out-Null
            $useDrive = $true
            $root = ($driveName + ':\')
        }

        # Non-recursive; filter to containers to stay PS 2.0-safe (no -Directory).
        Get-ChildItem -Path $root -Force -ErrorAction Stop |
            Where-Object { $_.PSIsContainer }
    }
    finally {
        if ($useDrive) {
            Remove-PSDrive -Name $driveName -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-Inventory {
    $records = New-Object System.Collections.ArrayList

    foreach ($server in $ComputerName) {
        Write-Log ("Enumerating shares on {0} ..." -f $server)

        $shares = $null
        try {
            $shares = Get-ServerShare -Server $server
        }
        catch {
            Write-Log ("Cannot enumerate shares on {0}: {1}" -f $server, $_.Exception.Message) -Level ERROR
            [void]$records.Add( (New-InventoryRecord -ServerName $server -ShareName '' -SharePath '' -ShareUnc '' -Folder '' -FolderUnc '' -LastWriteTime '' -Note ("SERVER UNREACHABLE: " + $_.Exception.Message)) )
            continue
        }

        if (-not $shares) {
            Write-Log ("{0}: no user disk shares found." -f $server) -Level WARN
            [void]$records.Add( (New-InventoryRecord -ServerName $server -ShareName '' -SharePath '' -ShareUnc '' -Folder '' -FolderUnc '' -LastWriteTime '' -Note 'NO SHARES') )
            continue
        }

        Write-Log ("{0}: {1} share(s) to inspect." -f $server, @($shares).Count)

        foreach ($share in $shares) {
            $shareUnc = '\\{0}\{1}' -f $server, $share.Name

            $folders = $null
            try {
                $folders = Get-ShareFirstLevelFolder -ShareUnc $shareUnc
            }
            catch {
                Write-Log ("{0}: cannot list folders in {1}: {2}" -f $server, $shareUnc, $_.Exception.Message) -Level WARN
                [void]$records.Add( (New-InventoryRecord -ServerName $server -ShareName $share.Name -SharePath $share.Path -ShareUnc $shareUnc -Folder '' -FolderUnc '' -LastWriteTime '' -Note ("FOLDER ENUM FAILED: " + $_.Exception.Message)) )
                continue
            }

            if (-not $folders) {
                [void]$records.Add( (New-InventoryRecord -ServerName $server -ShareName $share.Name -SharePath $share.Path -ShareUnc $shareUnc -Folder '<none>' -FolderUnc '' -LastWriteTime '' -Note 'No first-level subfolders') )
                continue
            }

            foreach ($f in $folders) {
                $lwt = ''
                if ($f.LastWriteTime) { $lwt = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss') }
                [void]$records.Add( (New-InventoryRecord -ServerName $server -ShareName $share.Name -SharePath $share.Path -ShareUnc $shareUnc -Folder $f.Name -FolderUnc ($shareUnc + '\' + $f.Name) -LastWriteTime $lwt -Note '') )
            }
        }
    }

    $records
}

#endregion

#region --------------------------------------------------------------- Main

try {
    Initialize-OutputDir -Dir $OutputDir
    Write-Log ("Get-ShareFolderInventory_v1 started. Targets: {0}. IncludeHidden={1}." -f ($ComputerName -join ', '), [bool]$IncludeHidden)

    $records = Invoke-Inventory

    # Multi-server scope: no server name in the file name; ServerName column attributes rows.
    $csv = Join-Path $OutputDir ("ShareFolderInventory_{0}.csv" -f $script:RunStamp)
    $records | Export-Csv -Path $csv -NoTypeInformation -Encoding UTF8

    $folderRows = @($records | Where-Object { $_.Folder -and $_.Folder -ne '<none>' -and -not $_.Note })
    $shareCount = @($records | Where-Object { $_.ShareName } | Group-Object ServerName, ShareName).Count
    Write-Log ("Inventory complete: {0} server(s), {1} share(s), {2} first-level folder(s). Saved to {3}" -f @($ComputerName).Count, $shareCount, $folderRows.Count, $csv)

    # Return objects to the pipeline for further ad-hoc analysis.
    $records
}
catch {
    Write-Log ("Fatal error: {0}" -f $_.Exception.Message) -Level ERROR
    Write-Log ($_.ScriptStackTrace) -Level ERROR
    throw
}
finally {
    Write-Log "Get-ShareFolderInventory_v1 finished."
}

#endregion
