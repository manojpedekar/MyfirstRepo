<#
.SYNOPSIS
    Exports configured shares and the NTFS permission report for each share, across one
    or more servers. Windows Server 2008 R2 / PowerShell 2.0 compatible version.

.DESCRIPTION
    Get-ShareNtfsPermissionReport_v1_WS2008R2.ps1 is the down-level counterpart to
    Get-ShareNtfsPermissionReport_v1.ps1. For every target server it:

        1. Enumerates disk shares via WMI Win32_Share (works on Windows Server 2008 R2
           / PowerShell 2.0, which has no Get-SmbShare).
        2. For each share, reads the NTFS access control list (ACL) through the share's
           UNC path (\\server\share) and flattens it to one row per access control entry
           (ACE). Reading via the UNC path, rather than requiring PowerShell Remoting on
           the target, keeps this version dependency-free on down-level servers.

    It produces two CSVs:
        - ShareInventory_<timestamp>.csv  — one row per share.
        - NtfsPermissions_<timestamp>.csv — one row per ACE per share.

    SCOPE / SERVER-NAME ATTRIBUTION (per repository standard)
        This is MULTI-SERVER scope (it targets one or more servers), so the server name
        is NOT put in the output file names; instead every row carries a ServerName
        column. The run log is a single appending file,
        Get-ShareNtfsPermissionReport_v1_WS2008R2.log.

    COMPATIBILITY
        Written to run on Windows PowerShell 2.0+ (Windows Server 2008 R2) as well as
        modern hosts: uses WMI (not Get-SmbShare), New-Object PSObject (not
        [PSCustomObject]), a single Export-Csv at the end (not -Append), and sequential
        (not parallel) processing. For Server 2012+ with PowerShell 7+, prefer
        Get-ShareNtfsPermissionReport_v1.ps1 instead, which adds parallel execution and
        remote-registry-free NTFS reads via PowerShell Remoting.

.PARAMETER ComputerName
    One or more target servers. Defaults to the local computer.

.PARAMETER IncludeHidden
    Include administrator-created hidden shares (names ending in '$'). Built-in admin
    shares (C$, ADMIN$, IPC$, PRINT$) are always excluded. Default: hidden shares skipped.

.PARAMETER Credential
    Optional credential for both the WMI query and the UNC path access (share enumeration
    and NTFS ACL read). If omitted, the current user's integrated authentication is used.

.PARAMETER OutputDir
    Directory for the report CSVs and the run log. Default C:\temp. Created if missing.

.EXAMPLE
    .\Get-ShareNtfsPermissionReport_v1_WS2008R2.ps1 -ComputerName SRV01,SRV02,SRV03

.EXAMPLE
    .\Get-ShareNtfsPermissionReport_v1_WS2008R2.ps1 -ComputerName SRV01 -IncludeHidden -Credential (Get-Credential)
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
    # (attribution lives in the ServerName column of each report).
    $script:LogFile = Join-Path $Dir 'Get-ShareNtfsPermissionReport_v1_WS2008R2.log'
}

function New-ShareRecord {
    param(
        [string]$ServerName,
        [string]$ShareName,
        [string]$LocalPath,
        [string]$UncPath,
        [string]$Description,
        [string]$Note
    )
    $o = New-Object PSObject
    $o | Add-Member -MemberType NoteProperty -Name ServerName  -Value $ServerName
    $o | Add-Member -MemberType NoteProperty -Name ShareName   -Value $ShareName
    $o | Add-Member -MemberType NoteProperty -Name LocalPath   -Value $LocalPath
    $o | Add-Member -MemberType NoteProperty -Name UNCPath     -Value $UncPath
    $o | Add-Member -MemberType NoteProperty -Name Description -Value $Description
    $o | Add-Member -MemberType NoteProperty -Name Note        -Value $Note
    $o
}

function New-NtfsAceRecord {
    param(
        [string]$ServerName,
        [string]$ShareName,
        [string]$LocalPath,
        [string]$Owner,
        [string]$IdentityReference,
        [string]$FileSystemRights,
        [string]$AccessControlType,
        [string]$IsInherited,
        [string]$InheritanceFlags,
        [string]$PropagationFlags,
        [string]$Note
    )
    $o = New-Object PSObject
    $o | Add-Member -MemberType NoteProperty -Name ServerName        -Value $ServerName
    $o | Add-Member -MemberType NoteProperty -Name ShareName         -Value $ShareName
    $o | Add-Member -MemberType NoteProperty -Name LocalPath         -Value $LocalPath
    $o | Add-Member -MemberType NoteProperty -Name Owner             -Value $Owner
    $o | Add-Member -MemberType NoteProperty -Name IdentityReference -Value $IdentityReference
    $o | Add-Member -MemberType NoteProperty -Name FileSystemRights  -Value $FileSystemRights
    $o | Add-Member -MemberType NoteProperty -Name AccessControlType -Value $AccessControlType
    $o | Add-Member -MemberType NoteProperty -Name IsInherited       -Value $IsInherited
    $o | Add-Member -MemberType NoteProperty -Name InheritanceFlags  -Value $InheritanceFlags
    $o | Add-Member -MemberType NoteProperty -Name PropagationFlags  -Value $PropagationFlags
    $o | Add-Member -MemberType NoteProperty -Name Note              -Value $Note
    $o
}

#endregion

#region --------------------------------------------------------------- Collection

function Get-ServerShare {
    <#
        Returns Win32_Share disk shares for one server, excluding built-in admin shares
        and (unless -IncludeHiddenShares) other hidden ($-suffixed) shares.
    #>
    param(
        [string]$Server,
        [switch]$IncludeHiddenShares,
        [System.Management.Automation.PSCredential]$Cred
    )

    $wmiParams = @{
        Class        = 'Win32_Share'
        ComputerName = $Server
        # Type 0 = Disk Drive. Excludes print queues, IPC, and admin device shares.
        Filter       = 'Type = 0'
        ErrorAction  = 'Stop'
    }
    if ($Cred) { $wmiParams['Credential'] = $Cred }

    $shares = Get-WmiObject @wmiParams

    $builtIn = @('ADMIN$', 'IPC$', 'PRINT$', 'C$', 'D$', 'E$', 'F$', 'G$')
    $shares | Where-Object {
        $name = $_.Name
        if ($builtIn -contains $name.ToUpper()) { return $false }
        if (-not $IncludeHiddenShares -and $name.EndsWith('$')) { return $false }
        $true
    }
}

function Get-NtfsAclViaUnc {
    <#
        Returns the NTFS ACL for a share's UNC path. Uses a temporary PSDrive when a
        credential is supplied so UNC auth works on PS 2.0.
    #>
    param(
        [string]$ShareUnc,
        [System.Management.Automation.PSCredential]$Cred
    )

    $useDrive  = $false
    $driveName = $null
    $target    = $ShareUnc

    try {
        if ($Cred) {
            $driveName = 'SPR' + ([Math]::Abs($ShareUnc.GetHashCode()) % 100000)
            New-PSDrive -Name $driveName -PSProvider FileSystem -Root $ShareUnc -Credential $Cred -ErrorAction Stop | Out-Null
            $useDrive = $true
            $target   = ($driveName + ':\')
        }

        Get-Acl -LiteralPath $target -ErrorAction Stop
    }
    finally {
        if ($useDrive) {
            Remove-PSDrive -Name $driveName -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-Collection {
    $shareRecords = New-Object System.Collections.ArrayList
    $aceRecords   = New-Object System.Collections.ArrayList

    foreach ($server in $ComputerName) {
        Write-Log ("Enumerating shares on {0} ..." -f $server)

        $shares = $null
        try {
            $shares = Get-ServerShare -Server $server -IncludeHiddenShares:$IncludeHidden -Cred $Credential
        }
        catch {
            Write-Log ("Cannot enumerate shares on {0}: {1}" -f $server, $_.Exception.Message) -Level ERROR
            [void]$shareRecords.Add( (New-ShareRecord -ServerName $server -ShareName '' -LocalPath '' -UncPath '' -Description '' -Note ("SERVER UNREACHABLE: " + $_.Exception.Message)) )
            continue
        }

        if (-not $shares) {
            Write-Log ("{0}: no user disk shares found." -f $server) -Level WARN
            [void]$shareRecords.Add( (New-ShareRecord -ServerName $server -ShareName '' -LocalPath '' -UncPath '' -Description '' -Note 'NO SHARES') )
            continue
        }

        Write-Log ("{0}: {1} share(s) to inspect." -f $server, @($shares).Count)

        foreach ($share in $shares) {
            $shareUnc = '\\{0}\{1}' -f $server, $share.Name
            [void]$shareRecords.Add( (New-ShareRecord -ServerName $server -ShareName $share.Name -LocalPath $share.Path -UncPath $shareUnc -Description $share.Description -Note '') )

            try {
                $acl = Get-NtfsAclViaUnc -ShareUnc $shareUnc -Cred $Credential

                foreach ($ace in $acl.Access) {
                    [void]$aceRecords.Add( (New-NtfsAceRecord -ServerName $server -ShareName $share.Name -LocalPath $share.Path `
                            -Owner $acl.Owner -IdentityReference $ace.IdentityReference `
                            -FileSystemRights $ace.FileSystemRights -AccessControlType $ace.AccessControlType `
                            -IsInherited $ace.IsInherited -InheritanceFlags $ace.InheritanceFlags `
                            -PropagationFlags $ace.PropagationFlags -Note '') )
                }
            }
            catch {
                Write-Log ("{0}: cannot read NTFS ACL for {1}: {2}" -f $server, $shareUnc, $_.Exception.Message) -Level WARN
                [void]$aceRecords.Add( (New-NtfsAceRecord -ServerName $server -ShareName $share.Name -LocalPath $share.Path `
                        -Owner '' -IdentityReference '' -FileSystemRights '' -AccessControlType '' `
                        -IsInherited '' -InheritanceFlags '' -PropagationFlags '' `
                        -Note ("NTFS READ FAILED: " + $_.Exception.Message)) )
            }
        }
    }

    @{ Shares = $shareRecords; Aces = $aceRecords }
}

#endregion

#region --------------------------------------------------------------- Main

try {
    Initialize-OutputDir -Dir $OutputDir
    Write-Log ("Get-ShareNtfsPermissionReport_v1_WS2008R2 started. Targets: {0}. IncludeHidden={1}." -f ($ComputerName -join ', '), [bool]$IncludeHidden)

    $collection = Invoke-Collection

    # Multi-server scope: no server name in the file names; ServerName column attributes rows.
    $shareCsv = Join-Path $OutputDir ("ShareInventory_{0}.csv" -f $script:RunStamp)
    $aceCsv   = Join-Path $OutputDir ("NtfsPermissions_{0}.csv" -f $script:RunStamp)

    $collection.Shares | Export-Csv -Path $shareCsv -NoTypeInformation -Encoding UTF8
    $collection.Aces   | Export-Csv -Path $aceCsv   -NoTypeInformation -Encoding UTF8

    # NOTE: $collection.Shares / .Aces are ArrayList objects; wrapping an ArrayList directly
    # in @(...) inside this try/catch/finally can throw a spurious "Argument types do not
    # match" from the PowerShell interpreter's enumerable binder. Use Measure-Object / the
    # ArrayList's native .Count instead of @(...) on the collection itself.
    $shareCount = ($collection.Shares | Where-Object { $_.ShareName } | Measure-Object).Count
    $aceCount   = $collection.Aces.Count
    Write-Log ("Collection complete: {0} server(s), {1} share(s), {2} ACE(s). Shares -> {3}; Permissions -> {4}" -f @($ComputerName).Count, $shareCount, $aceCount, $shareCsv, $aceCsv)

    $collection.Shares
    $collection.Aces
}
catch {
    Write-Log ("Fatal error: {0}" -f $_.Exception.Message) -Level ERROR
    Write-Log ($_.ScriptStackTrace) -Level ERROR
    throw
}
finally {
    Write-Log 'Get-ShareNtfsPermissionReport_v1_WS2008R2 finished.'
}

#endregion
