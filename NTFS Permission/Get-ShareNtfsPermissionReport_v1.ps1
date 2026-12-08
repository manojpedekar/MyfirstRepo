<#
.SYNOPSIS
    Exports configured SMB shares and the NTFS permission report for each share, across
    one or more servers.

.DESCRIPTION
    Get-ShareNtfsPermissionReport_v1.ps1 is a share + NTFS permission discovery tool.
    For every target server it:

        1. Enumerates SMB shares via Get-SmbShare (Server 2012+ / PowerShell 3+).
        2. For each share, reads the NTFS access control list (ACL) of the share's local
           path and flattens it to one row per access control entry (ACE).

    It produces two CSVs:
        - ShareInventory_<timestamp>.csv  — one row per share.
        - NtfsPermissions_<timestamp>.csv — one row per ACE per share.

    SCOPE / SERVER-NAME ATTRIBUTION (per repository standard)
        This is MULTI-SERVER scope (it targets one or more servers), so the server name
        is NOT put in the output file names; instead every row carries a ServerName
        column. The run log is a single appending file,
        Get-ShareNtfsPermissionReport_v1.log.

    COMPATIBILITY
        Requires PowerShell 3.0+ and Get-SmbShare (Windows Server 2012+). For Windows
        Server 2008 R2, use Get-ShareNtfsPermissionReport_v1_WS2008R2.ps1 instead.

    REMOTE NTFS READ
        NTFS permissions are read on the TARGET server itself (local path), not through
        the UNC path, so the result reflects the real filesystem ACL. For the local
        computer, Get-Acl runs directly. For remote computers, the ACL is read via
        PowerShell Remoting (Invoke-Command), so WinRM must be enabled on the targets.

    PARALLEL EXECUTION
        When running under PowerShell 7+, servers are processed in parallel using
        ForEach-Object -Parallel, bounded by -ThrottleLimit. On PowerShell 5.1, servers
        are processed sequentially.

.PARAMETER ComputerName
    One or more target servers. Defaults to the local computer.

.PARAMETER IncludeHidden
    Include hidden/administrator shares (names ending in '$', e.g. C$, ADMIN$, IPC$).
    Default: hidden shares are skipped.

.PARAMETER Credential
    Optional credential used for the CIM session (share enumeration), the PowerShell
    Remoting session (remote NTFS read), and local Get-Acl calls. If omitted, the
    current user's integrated authentication is used.

.PARAMETER OutputDir
    Directory for the report CSVs and the run log. Default C:\temp. Created if missing.

.PARAMETER ThrottleLimit
    Maximum number of servers processed concurrently when running on PowerShell 7+.
    Default 5. Ignored (sequential) on PowerShell 5.1.

.EXAMPLE
    .\Get-ShareNtfsPermissionReport_v1.ps1

.EXAMPLE
    .\Get-ShareNtfsPermissionReport_v1.ps1 -ComputerName SRV01,SRV02,SRV03 -ThrottleLimit 10

.EXAMPLE
    .\Get-ShareNtfsPermissionReport_v1.ps1 -ComputerName SRV01,SRV02 -IncludeHidden -Credential (Get-Credential)
#>

[CmdletBinding()]
param(
    [string[]]$ComputerName = @($env:COMPUTERNAME),

    [switch]$IncludeHidden,

    [System.Management.Automation.PSCredential]$Credential,

    [string]$OutputDir = 'C:\temp',

    [ValidateRange(1, 64)]
    [int]$ThrottleLimit = 5
)

$ErrorActionPreference = 'Stop'

#region --------------------------------------------------------------- Logging / setup

$script:RunStamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$script:LogFile  = $null
$script:LogMutex = New-Object System.Threading.Mutex($false, 'Get-ShareNtfsPermissionReport_LogMutex')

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
        [void]$script:LogMutex.WaitOne()
        try { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 }
        catch { Write-Warning "Could not write to log file '$script:LogFile': $_" }
        finally { $script:LogMutex.ReleaseMutex() }
    }
}

function Initialize-OutputDir {
    param([string]$Dir)
    if (-not (Test-Path -LiteralPath $Dir)) {
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    }
    # Multi-server scope: single appending log, no server name in the file name
    # (attribution lives in the ServerName column of each report).
    $script:LogFile = Join-Path $Dir 'Get-ShareNtfsPermissionReport_v1.log'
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
    [PSCustomObject]@{
        ServerName  = $ServerName
        ShareName   = $ShareName
        LocalPath   = $LocalPath
        UNCPath     = $UncPath
        Description = $Description
        Note        = $Note
    }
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
    [PSCustomObject]@{
        ServerName        = $ServerName
        ShareName         = $ShareName
        LocalPath         = $LocalPath
        Owner             = $Owner
        IdentityReference = $IdentityReference
        FileSystemRights  = $FileSystemRights
        AccessControlType = $AccessControlType
        IsInherited       = $IsInherited
        InheritanceFlags  = $InheritanceFlags
        PropagationFlags  = $PropagationFlags
        Note              = $Note
    }
}

#endregion

#region --------------------------------------------------------------- Collection

function Get-ServerShare {
    <#
        Returns non-special SMB shares for one server (unless -IncludeHiddenShares),
        using a CIM session so an explicit credential can be supplied.
    #>
    param(
        [string]$Server,
        [switch]$IncludeHiddenShares,
        [System.Management.Automation.PSCredential]$Cred
    )

    $cimParams = @{ ComputerName = $Server; ErrorAction = 'Stop' }
    if ($Cred) { $cimParams['Credential'] = $Cred }
    $session = New-CimSession @cimParams

    try {
        $shares = Get-SmbShare -CimSession $session -ErrorAction Stop
        if (-not $IncludeHiddenShares) {
            $shares = $shares | Where-Object { $_.Special -eq $false }
        }
        $shares
    }
    finally {
        Remove-CimSession -CimSession $session -ErrorAction SilentlyContinue
    }
}

function Get-NtfsAcl {
    <#
        Returns the NTFS ACL for a local path on a given server: Get-Acl directly for the
        local computer, Invoke-Command (PowerShell Remoting) for remote computers.
    #>
    param(
        [string]$Server,
        [string]$Path,
        [System.Management.Automation.PSCredential]$Cred
    )

    $isLocal = $Server -eq $env:COMPUTERNAME -or $Server -eq 'localhost' -or $Server -eq '.'

    if ($isLocal) {
        Get-Acl -LiteralPath $Path -ErrorAction Stop
    }
    else {
        $icmParams = @{
            ComputerName = $Server
            ErrorAction  = 'Stop'
            ScriptBlock  = { Get-Acl -LiteralPath $using:Path -ErrorAction Stop }
        }
        if ($Cred) { $icmParams['Credential'] = $Cred }
        Invoke-Command @icmParams
    }
}

function Invoke-ServerCollection {
    <#
        Collects share records and NTFS ACE records for a single server. Returns a
        hashtable with Shares and Aces arrays so one call yields both report types.
    #>
    param(
        [string]$Server,
        [switch]$IncludeHiddenShares,
        [System.Management.Automation.PSCredential]$Cred
    )

    $shareRecords = New-Object System.Collections.Generic.List[object]
    $aceRecords   = New-Object System.Collections.Generic.List[object]

    $shares = $null
    try {
        $shares = Get-ServerShare -Server $Server -IncludeHiddenShares:$IncludeHiddenShares -Cred $Cred
    }
    catch {
        $shareRecords.Add( (New-ShareRecord -ServerName $Server -ShareName '' -LocalPath '' -UncPath '' -Description '' -Note ("SERVER UNREACHABLE: " + $_.Exception.Message)) )
        return @{ Shares = $shareRecords; Aces = $aceRecords }
    }

    if (-not $shares) {
        $shareRecords.Add( (New-ShareRecord -ServerName $Server -ShareName '' -LocalPath '' -UncPath '' -Description '' -Note 'NO SHARES') )
        return @{ Shares = $shareRecords; Aces = $aceRecords }
    }

    foreach ($share in $shares) {
        $uncPath = '\\{0}\{1}' -f $Server, $share.Name
        $shareRecords.Add( (New-ShareRecord -ServerName $Server -ShareName $share.Name -LocalPath $share.Path -UncPath $uncPath -Description $share.Description -Note '') )

        try {
            $acl = Get-NtfsAcl -Server $Server -Path $share.Path -Cred $Cred

            foreach ($ace in $acl.Access) {
                $aceRecords.Add( (New-NtfsAceRecord -ServerName $Server -ShareName $share.Name -LocalPath $share.Path `
                        -Owner $acl.Owner -IdentityReference $ace.IdentityReference `
                        -FileSystemRights $ace.FileSystemRights -AccessControlType $ace.AccessControlType `
                        -IsInherited $ace.IsInherited -InheritanceFlags $ace.InheritanceFlags `
                        -PropagationFlags $ace.PropagationFlags -Note '') )
            }
        }
        catch {
            $aceRecords.Add( (New-NtfsAceRecord -ServerName $Server -ShareName $share.Name -LocalPath $share.Path `
                    -Owner '' -IdentityReference '' -FileSystemRights '' -AccessControlType '' `
                    -IsInherited '' -InheritanceFlags '' -PropagationFlags '' `
                    -Note ("NTFS READ FAILED: " + $_.Exception.Message)) )
        }
    }

    @{ Shares = $shareRecords; Aces = $aceRecords }
}

function Invoke-Collection {
    $allShares = New-Object System.Collections.Generic.List[object]
    $allAces   = New-Object System.Collections.Generic.List[object]

    $useParallel = $PSVersionTable.PSVersion.Major -ge 7 -and @($ComputerName).Count -gt 1

    if ($useParallel) {
        Write-Log ("Processing {0} server(s) in parallel (ThrottleLimit={1})." -f @($ComputerName).Count, $ThrottleLimit)

        # Functions do not flow into a -Parallel runspace via $using:, which only works on
        # variables. Capture the helper function bodies as text here (parent scope, no
        # $using: needed) and re-create them inside each runspace via Invoke-Expression.
        $funcText = @"
function Get-ServerShare { ${function:Get-ServerShare} }
function Get-NtfsAcl { ${function:Get-NtfsAcl} }
function New-ShareRecord { ${function:New-ShareRecord} }
function New-NtfsAceRecord { ${function:New-NtfsAceRecord} }
function Invoke-ServerCollection { ${function:Invoke-ServerCollection} }
"@

        $results = $ComputerName | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
            $server              = $_
            $includeHiddenShares = $using:IncludeHidden
            $cred                = $using:Credential

            Invoke-Expression $using:funcText

            Invoke-ServerCollection -Server $server -IncludeHiddenShares:$includeHiddenShares -Cred $cred
        }

        foreach ($r in $results) {
            foreach ($s in $r.Shares) { $allShares.Add($s) }
            foreach ($a in $r.Aces)   { $allAces.Add($a) }
        }
    }
    else {
        if ($PSVersionTable.PSVersion.Major -lt 7) {
            Write-Log 'PowerShell 7+ not detected; processing servers sequentially.'
        }

        foreach ($server in $ComputerName) {
            Write-Log ("Processing server {0} ..." -f $server)
            $r = Invoke-ServerCollection -Server $server -IncludeHiddenShares:$IncludeHidden -Cred $Credential
            foreach ($s in $r.Shares) { $allShares.Add($s) }
            foreach ($a in $r.Aces)   { $allAces.Add($a) }
        }
    }

    @{ Shares = $allShares; Aces = $allAces }
}

#endregion

#region --------------------------------------------------------------- Main

try {
    Initialize-OutputDir -Dir $OutputDir
    Write-Log ("Get-ShareNtfsPermissionReport_v1 started. Targets: {0}. IncludeHidden={1}." -f ($ComputerName -join ', '), [bool]$IncludeHidden)

    $collection = Invoke-Collection

    # Multi-server scope: no server name in the file names; ServerName column attributes rows.
    $shareCsv = Join-Path $OutputDir ("ShareInventory_{0}.csv" -f $script:RunStamp)
    $aceCsv   = Join-Path $OutputDir ("NtfsPermissions_{0}.csv" -f $script:RunStamp)

    $collection.Shares | Export-Csv -Path $shareCsv -NoTypeInformation -Encoding UTF8
    $collection.Aces   | Export-Csv -Path $aceCsv   -NoTypeInformation -Encoding UTF8

    # NOTE: $collection.Shares / .Aces are System.Collections.Generic.List[object]; wrapping
    # a generic List directly in @(...) inside this try/catch/finally can throw a spurious
    # "Argument types do not match" from the PowerShell interpreter's enumerable binder.
    # Use Measure-Object / the List's native .Count instead of @(...) on the List itself.
    $shareCount = ($collection.Shares | Where-Object { $_.ShareName } | Measure-Object).Count
    $aceCount   = $collection.Aces.Count
    Write-Log ("Collection complete: {0} server(s), {1} share(s), {2} ACE(s). Shares -> {3}; Permissions -> {4}" -f @($ComputerName).Count, $shareCount, $aceCount, $shareCsv, $aceCsv)

    [PSCustomObject]@{
        ShareInventoryPath  = $shareCsv
        NtfsPermissionsPath = $aceCsv
        ServerCount         = @($ComputerName).Count
        ShareCount          = $shareCount
        AceCount            = $aceCount
    }
}
catch {
    Write-Log ("Fatal error: {0}" -f $_.Exception.Message) -Level ERROR
    Write-Log ($_.ScriptStackTrace) -Level ERROR
    throw
}
finally {
    Write-Log 'Get-ShareNtfsPermissionReport_v1 finished.'
}

#endregion
