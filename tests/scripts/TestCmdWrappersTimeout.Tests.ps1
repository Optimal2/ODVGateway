BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot '../../scripts/omp/test-cmd-wrappers.ps1'
    $script:RepoName = 'TimeoutFakeRepo'
    $script:TimeoutSeconds = 60
    # `ping -n N 127.0.0.1` takes about N-1 seconds. Keep the wrapper asleep
    # comfortably past the validation timeout so the timeout cleanup path runs.
    $script:PingCount = 95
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
        # A wrapper that simply outlives -PerRepositoryTimeoutSeconds. ping
        # needs no stdin, unlike timeout.exe, so it sleeps reliably under a
        # hidden redirected child process.
        Set-Content -LiteralPath (Join-Path $script:WrapperDir 'build-universal-package.cmd') `
            -Value "@echo off`r`nping -n $($script:PingCount) 127.0.0.1 >nul`r`n" `
            -Encoding Ascii

        # No name/start-time snapshot: other suites running in parallel spawn
        # their own cmd/ping stand-ins. The wrapper cmd.exe command line always
        # embeds the unique fixture root, and the script reports the wrapper
        # PID when it terminates the tree, so both identify only this tree.
        $script:Marker = Split-Path -Leaf $script:FixtureRoot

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

        # Anything still alive from this tree: a process whose command line
        # embeds the unique fixture root. The launched wrapper cmd.exe always
        # matches while it lives (its /c text quotes the wrapper path and the
        # output directory below the fixture root), so an empty result proves
        # the whole tree is gone: the fixture ping only ends with its parent.
        $script:Leftovers = @(
            Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue |
                Where-Object {
                    $null -ne $_.CommandLine -and $_.CommandLine.Contains($script:Marker)
                } |
                Select-Object -ExpandProperty ProcessId
        )
    }

    AfterAll {
        foreach ($leftoverId in @($script:Leftovers)) {
            try {
                Stop-Process -Id $leftoverId -Force -ErrorAction SilentlyContinue
            }
            catch { }
        }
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
        @($script:Leftovers) | Should -BeNullOrEmpty
    }
}
