# Run independently with Invoke-Pester -Path tests/scripts/LocalCiOffload.Tests.ps1.
Describe 'Local CI unit test offload' {
    BeforeAll {
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $step = Join-Path $root 'scripts/local-ci-unit.ps1'
        . (Join-Path $root 'scripts/local-ci-telemetry.ps1')
        $trx = '<TestRun><ResultSummary><Counters total="1" executed="1"/></ResultSummary></TestRun>'
        function python {
            $calls.Add(@($args))
            Set-Variable -Scope 1 -Name LASTEXITCODE -Value $adapterExit
            if ($adapterExit) { return }
            $manifest | Set-Content -LiteralPath (Join-Path $dest 'offload.json') -Encoding UTF8
            $folder = New-Item -ItemType Directory -Path (Join-Path $dest 'offload/TestResults')
            if ($remoteTrx) { $remoteTrx | Set-Content -LiteralPath (Join-Path $folder 'ODVGateway.Tests.trx') }
        }
        function dotnet {
            $calls.Add(@($args))
            Set-Variable -Scope 1 -Name LASTEXITCODE -Value $localExit
            $null = New-Item -ItemType Directory -Path $dest -Force
            if ($localTrx) { $localTrx | Set-Content -LiteralPath (Join-Path $dest 'local-ci-unit.trx') }
        }
        function Invoke-Step {
            & $step -Root $root -Project 'example.csproj' -Configuration Release -ResultsDirectory $dest
        }
    }
    BeforeEach {
        $savedAdapter = $env:LOCAL_CI_OFFLOAD
        $savedActions = $env:GITHUB_ACTIONS
        $env:LOCAL_CI_OFFLOAD = 'fake adapter.py'
        Remove-Item Env:GITHUB_ACTIONS -ErrorAction SilentlyContinue
        $calls = [Collections.Generic.List[object]]::new()
        $dest = Join-Path $TestDrive "unit results $([guid]::NewGuid())"
        $adapterExit = $localExit = 0
        $remoteTrx = $localTrx = $trx
        $manifest = '{"projects":{"ODVGateway.Tests":"Name~One|Name~Two Words"}}'
    }
    AfterEach {
        $env:LOCAL_CI_OFFLOAD = $savedAdapter
        $env:GITHUB_ACTIONS = $savedActions
    }

    It 'runs in full without calling the adapter for <_>' -ForEach 'unset','Actions' {
        if ($_ -eq 'unset') { Remove-Item Env:LOCAL_CI_OFFLOAD }
        else { $env:GITHUB_ACTIONS = 'true' }
        Invoke-Step
        $calls.Count | Should -Be 1
        $calls[0][0] | Should -Be 'test'
        $calls[0] | Should -Not -Contain '--filter'
    }
    It 'passes one filter argument and measures both result files' {
        Invoke-Step
        $calls.Count | Should -Be 2
        $calls[0] | Should -Be @('fake adapter.py', $root, $dest)
        $calls[1][-2] | Should -Be '--filter'
        $calls[1][-1] | Should -Be 'Name~One|Name~Two Words'
        (Get-LocalCiTrxCounters $dest unit).executed | Should -Be 2
    }
    It 'skips dotnet only for an explicit empty filter' {
        $manifest = '{"projects":{"ODVGateway.Tests":""}}'
        Invoke-Step
        $calls.Count | Should -Be 1
        (Get-LocalCiTrxCounters $dest unit).executed | Should -Be 1
    }
    It 'runs in full for an omitted project or exit <_>' -ForEach 0,3 {
        $adapterExit = $_
        $manifest = '{"projects":{}}'
        Invoke-Step
        $calls.Count | Should -Be 2
        $calls[1][0] | Should -Be 'test'
        $calls[1] | Should -Not -Contain '--filter'
    }
    It 'fails without fallback for adapter exit <_>' -ForEach 4,1,5 {
        $adapterExit = $_
        { Invoke-Step } | Should -Throw "*adapter exited with code $adapterExit*"
        $calls.Count | Should -Be 1
    }
    It 'rejects invalid manifest <_>' -ForEach @(
        '{', '{}', '{"projects":[]}', '[{"projects":{}}]', '{"projects":{"Other":""}}',
        '{"projects":{"ODVGateway.Tests":null}}', '{"projects":{"ODVGateway.Tests":" "}}',
        '{"projects":{"ODVGateway.Tests":"A","ODVGateway.Tests":""}}'
    ) {
        $manifest = $_
        { Invoke-Step } | Should -Throw '*Invalid offload.json*'
    }
    It 'fails on <_>' -ForEach 'missing remote','missing local','zero local','local failure' {
        switch ($_) {
            'missing remote' { $remoteTrx = $null }
            'missing local' { $localTrx = $null }
            'zero local' { $localTrx = $trx.Replace('executed="1"', 'executed="0"') }
            'local failure' { $localExit = 1 }
        }
        { Invoke-Step } | Should -Throw
    }
}
