<#
.SYNOPSIS
    Registers (or removes) a local Task Scheduler task that runs
    Manage-ShareUsage_v4.ps1 -Action Collect on a fixed interval.

.DESCRIPTION
    Register-ShareUsageTask_v1.ps1 creates a scheduled task on the LOCAL file server
    that snapshots every open SMB file on every share (Get-SmbOpenFile) by calling:

        powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass
                       -File C:\temp\Manage-ShareUsage_v4.ps1 -Action Collect

    No -PathFilter is passed, so all local shares are collected.

    Task design:
        * Runs as NT AUTHORITY\SYSTEM with highest privileges. Get-SmbOpenFile needs
          local administrator rights; SYSTEM needs no stored password.
        * Daily trigger at 00:00 that repeats every -IntervalMinutes for 24 hours.
          This form behaves the same on Windows Server 2012 through 2025. (A -Once
          trigger with an "indefinite" duration behaves differently between
          Server 2012 R2 and Server 2016+.)
        * StartWhenAvailable: a missed run (reboot, downtime) runs when possible.
        * MultipleInstances IgnoreNew: a slow run is never stacked.
        * ExecutionTimeLimit: a hung run is stopped.

    Logging:
        * This script appends to C:\temp\Register-ShareUsageTask_<ServerName>.log.
        * Each collection run appends to C:\temp\Manage-ShareUsage_<ServerName>.log
          (written by Manage-ShareUsage_v4.ps1 itself).
        * Snapshot data goes to <LogDir>\ShareOpenFiles_<ServerName>_YYYY-MM.csv.

    COMPATIBILITY
        Requires Windows Server 2012+ (ScheduledTasks module, PowerShell 3.0+).
        No Windows Server 2008 R2 version is provided on purpose: the task would call
        Manage-ShareUsage_v4.ps1 -Action Collect, which itself requires Server 2012+
        (Get-SmbOpenFile). On 2008 R2, schedule Collect-ShareOpenFiles-2k8.ps1 instead.

.PARAMETER ScriptPath
    Full path to Manage-ShareUsage_v4.ps1. Default C:\temp\Manage-ShareUsage_v4.ps1.

.PARAMETER TaskName
    Scheduled task name. Default 'Manage-ShareUsage Collect'.

.PARAMETER TaskPath
    Task Scheduler folder. Default '\SSNC\'.

.PARAMETER IntervalMinutes
    Minutes between collections (5-1440). Default 60.

.PARAMETER LogDir
    Passed to Manage-ShareUsage_v4.ps1 -LogDir. Default C:\temp\ShareUsageLogs.

.PARAMETER OutputDir
    Passed to Manage-ShareUsage_v4.ps1 -OutputDir, and used for this script's own log.
    Default C:\temp.

.PARAMETER ExecutionTimeLimitMinutes
    Maximum run time for one collection before Task Scheduler stops it. Default 30.

.PARAMETER RunNow
    Start the task once immediately after registration to validate it.

.PARAMETER Unregister
    Remove the task instead of creating it.

.PARAMETER Force
    Replace the task if it already exists.

.EXAMPLE
    # Register the hourly collection task (run from an elevated PowerShell):
    C:\temp\Register-ShareUsageTask_v1.ps1 -RunNow

.EXAMPLE
    # Collect every 15 minutes, replacing an existing task:
    C:\temp\Register-ShareUsageTask_v1.ps1 -IntervalMinutes 15 -Force

.EXAMPLE
    # Remove the task:
    C:\temp\Register-ShareUsageTask_v1.ps1 -Unregister

.OUTPUTS
    PSCustomObject describing the task (ServerName, TaskName, State, LastRunTime,
    LastTaskResult, NextRunTime, Action).
#>

[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Register')]
param(
    [Parameter(ParameterSetName = 'Register')]
    [ValidateNotNullOrEmpty()]
    [string]$ScriptPath = 'C:\temp\Manage-ShareUsage_v4.ps1',

    [ValidateNotNullOrEmpty()]
    [string]$TaskName = 'Manage-ShareUsage Collect',

    [ValidatePattern('^\\.*\\$')]
    [string]$TaskPath = '\SSNC\',

    [Parameter(ParameterSetName = 'Register')]
    [ValidateRange(5, 1440)]
    [int]$IntervalMinutes = 60,

    [Parameter(ParameterSetName = 'Register')]
    [ValidateNotNullOrEmpty()]
    [string]$LogDir = 'C:\temp\ShareUsageLogs',

    [ValidateNotNullOrEmpty()]
    [string]$OutputDir = 'C:\temp',

    [Parameter(ParameterSetName = 'Register')]
    [ValidateRange(1, 1440)]
    [int]$ExecutionTimeLimitMinutes = 30,

    [Parameter(ParameterSetName = 'Register')]
    [switch]$RunNow,

    [Parameter(ParameterSetName = 'Register')]
    [switch]$Force,

    [Parameter(Mandatory, ParameterSetName = 'Unregister')]
    [switch]$Unregister
)

$ErrorActionPreference = 'Stop'

#region --------------------------------------------------------------- Variables

$script:ServerName = $env:COMPUTERNAME
$script:LogFile    = Join-Path -Path $OutputDir -ChildPath ("Register-ShareUsageTask_{0}.log" -f $script:ServerName)
$script:ExitCode   = 0

#endregion

#region --------------------------------------------------------------- Helper functions

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'WARN'  { Write-Warning $line }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        default { Write-Host $line }
    }
    try { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 }
    catch { Write-Warning "Could not write to log file '$script:LogFile': $_" }
}

function Test-IsAdministrator {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object -TypeName Security.Principal.WindowsPrincipal -ArgumentList $identity
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-ScriptWriteAccess {
    <#
        The task runs as SYSTEM. If a non-administrative principal can modify the
        script file, that principal can run code as SYSTEM. Warn when that is the case.
    #>
    param([Parameter(Mandatory)][string]$Path)

    $riskyPrincipals = @('Everyone', 'BUILTIN\Users', 'NT AUTHORITY\Authenticated Users')
    # Only bits that change the file. Composite rights such as Modify and FullControl
    # include read bits, so testing against them would flag ReadAndExecute as well.
    $writeRights     = [Security.AccessControl.FileSystemRights]'WriteData, AppendData, Delete, ChangePermissions, TakeOwnership'

    $acl = Get-Acl -LiteralPath $Path
    foreach ($ace in $acl.Access) {
        if ($ace.AccessControlType -ne 'Allow') { continue }
        if ($riskyPrincipals -notcontains $ace.IdentityReference.Value) { continue }
        if (($ace.FileSystemRights -band $writeRights) -ne 0) {
            Write-Log ("SECURITY: '{0}' has '{1}' on '{2}'. The task runs as SYSTEM, so this principal can run code as SYSTEM. Restrict the file ACL to Administrators and SYSTEM." -f $ace.IdentityReference.Value, $ace.FileSystemRights, $Path) -Level WARN
        }
    }
}

function Get-TaskReport {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Path)

    $task = Get-ScheduledTask -TaskName $Name -TaskPath $Path -ErrorAction SilentlyContinue
    if (-not $task) { return $null }
    $info = Get-ScheduledTaskInfo -TaskName $Name -TaskPath $Path

    [PSCustomObject]@{
        ServerName     = $script:ServerName
        TaskName       = $task.TaskName
        TaskPath       = $task.TaskPath
        State          = $task.State
        RunAs          = $task.Principal.UserId
        LastRunTime    = $info.LastRunTime
        LastTaskResult = $info.LastTaskResult
        NextRunTime    = $info.NextRunTime
        Action         = '{0} {1}' -f $task.Actions[0].Execute, $task.Actions[0].Arguments
    }
}

#endregion

#region --------------------------------------------------------------- Main processing

try {
    if (-not (Test-Path -LiteralPath $OutputDir)) {
        New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
    }
    Write-Log ("Register-ShareUsageTask_v1 started. Mode='{0}', Server='{1}', Task='{2}{3}'." -f $PSCmdlet.ParameterSetName, $script:ServerName, $TaskPath, $TaskName)

    if (-not (Test-IsAdministrator)) {
        throw 'This script must run from an elevated (Run as administrator) PowerShell session.'
    }
    if (-not (Get-Module -ListAvailable -Name ScheduledTasks)) {
        throw 'The ScheduledTasks module is not available. Windows Server 2012 or later is required.'
    }

    $existing = Get-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue

    #region ----------------------------------------------------------- Unregister
    if ($Unregister) {
        if (-not $existing) {
            Write-Log ("Task '{0}{1}' does not exist. Nothing to remove." -f $TaskPath, $TaskName) -Level WARN
        }
        elseif ($PSCmdlet.ShouldProcess("$TaskPath$TaskName", 'Unregister scheduled task')) {
            Unregister-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Confirm:$false
            Write-Log ("Task '{0}{1}' removed." -f $TaskPath, $TaskName)
        }
        return
    }
    #endregion

    #region ----------------------------------------------------------- Register
    if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
        throw "Collection script not found: '$ScriptPath'. Copy Manage-ShareUsage_v4.ps1 there first."
    }
    if (-not (Get-Command -Name Get-SmbOpenFile -ErrorAction SilentlyContinue)) {
        Write-Log 'Get-SmbOpenFile is not available on this server. The task will register, but every collection run will fail.' -Level WARN
    }
    if ($existing -and -not $Force) {
        throw ("Task '{0}{1}' already exists. Use -Force to replace it, or -Unregister to remove it." -f $TaskPath, $TaskName)
    }

    # Files copied from a network share or downloaded carry a Zone.Identifier stream.
    Unblock-File -LiteralPath $ScriptPath
    Test-ScriptWriteAccess -Path $ScriptPath

    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action Collect -LogDir "{1}" -OutputDir "{2}"' -f $ScriptPath, $LogDir, $OutputDir
    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments -WorkingDirectory (Split-Path -Path $ScriptPath -Parent)

    # Daily at 00:00, repeating every IntervalMinutes for 24 hours. Same behavior on 2012-2025.
    $trigger   = New-ScheduledTaskTrigger -Daily -At '00:00'
    $repeat    = New-ScheduledTaskTrigger -Once -At '00:00' `
                     -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes) `
                     -RepetitionDuration (New-TimeSpan -Days 1)
    $trigger.Repetition = $repeat.Repetition

    $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet `
                     -StartWhenAvailable `
                     -AllowStartIfOnBatteries `
                     -DontStopIfGoingOnBatteries `
                     -MultipleInstances IgnoreNew `
                     -ExecutionTimeLimit (New-TimeSpan -Minutes $ExecutionTimeLimitMinutes)

    $description = 'Snapshots open SMB files on all local shares every {0} minute(s) for file-migration usage analysis. Runs {1} -Action Collect. Registered {2} by {3}.' -f `
                     $IntervalMinutes, $ScriptPath, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), [Security.Principal.WindowsIdentity]::GetCurrent().Name

    if ($PSCmdlet.ShouldProcess("$TaskPath$TaskName", 'Register scheduled task')) {
        $task = New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $description
        Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -InputObject $task -Force | Out-Null
        Write-Log ("Task '{0}{1}' registered. Interval={2} min, RunAs=SYSTEM, Action: powershell.exe {3}" -f $TaskPath, $TaskName, $IntervalMinutes, $arguments)

        if ($RunNow) {
            Start-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath
            Write-Log 'Started one validation run. Waiting up to 120 seconds for it to finish.'
            $deadline = (Get-Date).AddSeconds(120)
            do {
                Start-Sleep -Seconds 3
                $state = (Get-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath).State
            } while ($state -eq 'Running' -and (Get-Date) -lt $deadline)

            $result = (Get-ScheduledTaskInfo -TaskName $TaskName -TaskPath $TaskPath).LastTaskResult
            if ($state -eq 'Running') {
                Write-Log 'Validation run is still running after 120 seconds. Check the task later.' -Level WARN
            }
            elseif ($result -eq 0) {
                Write-Log ("Validation run succeeded (LastTaskResult=0). Check '{0}' and '{1}'." -f $LogDir, (Join-Path -Path $OutputDir -ChildPath ("Manage-ShareUsage_{0}.log" -f $script:ServerName)))
            }
            else {
                $script:ExitCode = 1
                Write-Log ("Validation run failed. LastTaskResult=0x{0:X8}. Check '{1}'." -f $result, (Join-Path -Path $OutputDir -ChildPath ("Manage-ShareUsage_{0}.log" -f $script:ServerName))) -Level ERROR
            }
        }
    }

    Get-TaskReport -Name $TaskName -Path $TaskPath
    #endregion
}
catch {
    $script:ExitCode = 1
    Write-Log ("Fatal error: {0}" -f $_.Exception.Message) -Level ERROR
    Write-Log ($_.ScriptStackTrace) -Level ERROR
    throw
}
finally {
    #region ----------------------------------------------------------- Summary
    Write-Log ("Register-ShareUsageTask_v1 finished. ExitCode={0}." -f $script:ExitCode)
    #endregion
}

#endregion
