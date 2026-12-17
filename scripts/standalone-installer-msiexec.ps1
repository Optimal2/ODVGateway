#requires -Version 7.0
<#
.SYNOPSIS
    Shared msiexec functions for the standalone-installer scripts and tests.

.DESCRIPTION
    Dot-source this file. Invoke-MsiExec runs msiexec with a time limit and stops its
    process tree when the limit expires. Remove-AddedProducts cleans up after an upgrade
    test and needs a Get-RelatedProductCodes function in the calling script.
#>

function Invoke-MsiExec {
    param(
        [string[]]$Arguments,
        [string]$Description,
        [hashtable]$Properties = @{},
        [int[]]$SuccessExitCodes = @(0, 3010),
        [ValidateRange(1, 86400)]
        [int]$TimeoutSeconds = 900,
        [string]$MsiExecPath = 'msiexec.exe'
    )

    # /qb and /qn+ are not accepted: they show a progress window or a final dialog.
    if (@($Arguments -match '^[/-](q|qn|quiet)$').Count -eq 0) {
        throw "$Description was not started: msiexec needs a quiet switch (/qn or /quiet)."
    }

    # msiexec expects PROPERTY="value", which ArgumentList would quote as
    # "PROPERTY=value" when the path contains spaces.
    $commandLine = foreach ($argument in $Arguments) {
        if ($argument -match '\s') { '"{0}"' -f $argument }
        else { $argument }
    }
    $propertyArguments = foreach ($property in $Properties.GetEnumerator()) {
        '{0}="{1}"' -f $property.Key, $property.Value
    }

    $logPath = '<no log requested>'
    for ($index = 0; $index -lt $Arguments.Count - 1; $index++) {
        if ($Arguments[$index] -match '^[/-]l') { $logPath = $Arguments[$index + 1] }
    }

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $MsiExecPath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.Arguments = (@($commandLine) + @($propertyArguments) + '/norestart') -join ' '

    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        # msiexec opens a modal help dialog, despite /qn, when it cannot parse its command line.
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            # This ends the processes the call started. The Windows Installer service is not one
            # of them and may still finish or roll back a transaction that had begun.
            $stopped = 'Its process tree was stopped.'
            try {
                $process.Kill($true)
                if (-not $process.WaitForExit(10000)) { $stopped = 'It was still running 10 seconds after the stop request.' }
            }
            catch {
                $stopped = "Stopping its process tree failed: $($_.Exception.Message)"
            }
            throw "$Description did not finish within $TimeoutSeconds seconds. $stopped Command line: $MsiExecPath $($startInfo.Arguments) Log: $logPath"
        }
        $exitCode = $process.ExitCode
    }
    finally {
        $process.Dispose()
    }

    Write-Host "$Description exit code: $exitCode"
    if ($exitCode -notin $SuccessExitCodes) {
        $failure = [System.InvalidOperationException]::new("$Description failed with exit code $exitCode. Log: $logPath")
        $failure.Data['ExitCode'] = $exitCode
        throw $failure
    }
    if ($exitCode -eq 3010) {
        Write-Host 'The installer requested a restart; no restart was initiated.'
    }
}

# The Windows Installer service holds this mutex while it executes a transaction.
function Wait-InstallerIdle {
    param(
        [int]$TimeoutSeconds = 600,
        [string]$MutexName = 'Global\_MSIExecute'
    )

    $mutex = $null
    if (-not [System.Threading.Mutex]::TryOpenExisting($MutexName, [ref]$mutex)) {
        return
    }
    try {
        try {
            $idle = $mutex.WaitOne($TimeoutSeconds * 1000)
        }
        catch [System.Threading.AbandonedMutexException] {
            $idle = $true
        }
        if (-not $idle) {
            throw "Windows Installer was still executing a transaction after $TimeoutSeconds seconds."
        }
        $mutex.ReleaseMutex()
    }
    finally {
        $mutex.Dispose()
    }
}

# Uninstalls the related products that are registered now but were not before the run, and
# returns their product codes. An install that timed out may still complete in the service, so
# what is registered decides, not which call succeeded.
function Remove-AddedProducts {
    param(
        [string]$UpgradeCode,
        [string[]]$ProductsBefore = @(),
        [string]$LogDirectory,
        [int]$MaxAttempts = 10,
        [int]$RetryDelaySeconds = 30,
        [string]$MsiExecPath = 'msiexec.exe'
    )

    Wait-InstallerIdle
    $added = @(Get-RelatedProductCodes -UpgradeCode $UpgradeCode | Where-Object { $_ -notin $ProductsBefore })
    foreach ($productCode in $added) {
        for ($attempt = 1; ; $attempt++) {
            try {
                # 1605: the product is no longer installed.
                Invoke-MsiExec -Description "Cleanup uninstall of $productCode" -MsiExecPath $MsiExecPath -SuccessExitCodes @(0, 1605, 3010) -Arguments @(
                    '/x', $productCode,
                    '/qn',
                    '/l*v', (Join-Path $LogDirectory "cleanup-uninstall-$($productCode.Trim('{}'))-$attempt.log")
                )
                break
            }
            catch {
                # 1618: another installation is in progress.
                if ($_.Exception.Data['ExitCode'] -ne 1618 -or $attempt -ge $MaxAttempts) {
                    throw
                }
                Write-Host "Windows Installer is busy; attempt $attempt of $MaxAttempts."
                Start-Sleep -Seconds $RetryDelaySeconds
            }
        }
    }
    return $added
}
