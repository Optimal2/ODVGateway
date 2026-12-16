<#
.SYNOPSIS
    Shared harness for tests/scripts/omp-artifact-unchanged/*.Tests.ps1.

.DESCRIPTION
    Dot-sourced from BeforeAll (Pester 6 runs every container in a separate
    session state where file-scope functions are not visible). Loads
    Test-OmpSigningReachable from scripts/test-omp-artifact-unchanged.ps1 by
    AST without running the script, and builds fake repository roots so the
    negative tests never touch the real build-omp-objects.ps1 or
    scripts/omp/.
#>

function Get-OmpCheckScriptPath {
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\scripts\test-omp-artifact-unchanged.ps1'))
}

function Get-OmpCheckFunction {
    # Loads one function from the OMP artifact check script by AST without
    # running the script, so unit tests exercise the grep predicate alone.
    param(
        [Parameter(Mandatory = $true)][string]$Name
    )

    $path = Get-OmpCheckScriptPath
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
    $function = $ast.Find({ param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq $Name
    }, $true)
    if ($null -eq $function) {
        throw "Function '$Name' was not found in $path."
    }
    return [scriptblock]::Create($function.Extent.Text)
}

function New-OmpCheckRepo {
    # Creates a fake repository root with a benign build-omp-objects.ps1 and
    # an empty scripts/omp directory. Tests add probe files afterwards.
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('odvgw-ompcheck-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'scripts/omp') -Force | Out-Null
    '# Benign OMP wrapper used only by the reachability tests.' | Set-Content -LiteralPath (Join-Path $root 'build-omp-objects.ps1') -Encoding UTF8
    return $root
}
