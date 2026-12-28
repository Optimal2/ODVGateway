BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot '../../scripts/omp/test-cmd-wrappers.ps1'
    $script:RepoName = 'TimeoutFakeRepo'
    $script:TimeoutSeconds = 60
    $script:SleepSeconds = 120
    # Outer bound for the whole child validation run (timeout + taskkill + exit).
    $script:ChildWaitMilliseconds = 240000
}

Describe 'test-cmd-wrappers timeout cleanup' {
    BeforeAll {
        $script:FixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('odvgw-tcw-timeout-' + [Guid]::NewGuid().ToString('N'))
        $script:WorkspaceRoot = Join-Path $script:FixtureRoot 'workspace'
        $script:RepoDir = Join-Path $script:WorkspaceRoot $script:RepoName
        $script:WrapperDir = Join-Path $script:RepoDir 'scripts/omp'
        $script:OutputRoot = Join-Path $script:FixtureRoot 'packages'
        $script:LogRoot = Join-Path $script:FixtureRoot 'logs'
        $script:ChildStdout = Join-Path $script:FixtureRoot 'child-stdout.log'
        $script:ChildStderr = Join-Path $script:FixtureRoot 'child-stderr.log'

        New-Item -ItemType Directory -Path $script:WrapperDir -Force | Out-Null
        New-Item -ItemType Directory -Path $script:OutputRoot -Force | Out-Null
        New-Item -ItemType Directory -Path $script:LogRoot -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:RepoDir 'omp-components.json') `
            -Value '{"repositoryKey": "TimeoutFakeRepo", "repositoryVersion": "0.0.1"}' `
            -Encoding Ascii
        # Both cmd and the child must be identifiable even if the parent exits first.
        # Record the child's PID before sleeping so a missing child cannot pass the test.
        $script:Marker = Split-Path -Leaf $script:FixtureRoot
        $script:PidFile = Join-Path $script:WrapperDir 'sleeper.pid'
        $sleeper = Join-Path $script:WrapperDir 'sleeper.ps1'
        Set-Content -LiteralPath $sleeper -Encoding Ascii -Value @(
            'Set-Content -LiteralPath (Join-Path $PSScriptRoot "sleeper.pid") -Value $PID'
            "Start-Sleep -Seconds $($script:SleepSeconds)"
        )
        Set-Content -LiteralPath (Join-Path $script:WrapperDir 'build-universal-package.cmd') `
            -Value "@echo off`r`npwsh -NoProfile -NonInteractive -WindowStyle Hidden -File `"%~dp0sleeper.ps1`" >nul 2>&1`r`n" `
            -Encoding Ascii

        # Start-Process joins the array without quoting, so every path is quoted
        # here: the temporary directory can contain a space.
        $arguments = @(
            '-NoProfile', '-NonInteractive', '-File', "`"$($script:ScriptPath)`"",
            '-WorkspaceRoot', "`"$($script:WorkspaceRoot)`"",
            '-RepositoryName', $script:RepoName,
            '-PerRepositoryTimeoutSeconds', "$($script:TimeoutSeconds)",
            '-OutputRoot', "`"$($script:OutputRoot)`"",
            '-LogRoot', "`"$($script:LogRoot)`""
        )
        $script:Child = Start-Process -FilePath 'pwsh' -ArgumentList $arguments `
            -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $script:ChildStdout -RedirectStandardError $script:ChildStderr
        $exited = $script:Child.WaitForExit($script:ChildWaitMilliseconds)
        if (-not $exited) {
            try { $script:Child.Kill() } catch { }
            throw "Validation child did not finish within $($script:ChildWaitMilliseconds) ms."
        }
        $script:ChildExitCode = $script:Child.ExitCode
        $script:ChildOutput = if (Test-Path -LiteralPath $script:ChildStdout) {
            Get-Content -LiteralPath $script:ChildStdout -Raw
        }
        else { '' }
        $script:ChildError = if (Test-Path -LiteralPath $script:ChildStderr) {
            Get-Content -LiteralPath $script:ChildStderr -Raw
        }
        else { '' }

        $script:Leftovers = @(
            Get-CimInstance -ClassName Win32_Process -Filter "Name = 'cmd.exe' OR Name = 'pwsh.exe'" -ErrorAction Stop |
                Where-Object {
                    $null -ne $_.CommandLine -and $_.CommandLine.Contains($script:Marker)
                } |
                Select-Object -ExpandProperty ProcessId
        )
    }

    AfterAll {
        # The fixture child exits by itself after its bounded sleep. Never
        # terminate a process by a PID from an earlier snapshot.
        if ($null -ne $script:Child) {
            try { $script:Child.Dispose() } catch { }
        }
        if ($script:FixtureRoot -and (Test-Path -LiteralPath $script:FixtureRoot)) {
            Remove-Item -LiteralPath $script:FixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Completes with the documented validation-failure exit code' {
        $script:ChildExitCode | Should -Be 1
    }

    It 'Reports status Timeout for the sleeping wrapper' {
        # Case-sensitive: the progress line says "timeout: 60 seconds" in
        # lowercase, while only a real result row carries status 'Timeout'.
        $script:ChildOutput | Should -CMatch '\bTimeout\b'
        $script:ChildError | Should -Not -Match 'Cannot convert value to type System\.String'
    }

    It 'Leaves no wrapper process tree running afterwards' {
        $sleeperId = [int](Get-Content -LiteralPath $script:PidFile -ErrorAction Stop)
        $sleeperId | Should -BeGreaterThan 0
        Get-Process -Id $sleeperId -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        @($script:Leftovers) | Should -BeNullOrEmpty
    }
}
