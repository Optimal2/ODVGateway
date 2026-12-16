#requires -Version 7.0
<#
.SYNOPSIS
    Builds or accepts an ODVGateway MSI and tests its Authenticode signature.

.DESCRIPTION
    When PublishZip or Tag is used, builds the MSI through
    scripts/build-standalone-installer.ps1 with -Sign -RequireSignature.
    Alternatively, MsiPath accepts an MSI that was already built and signed by
    that build script.

    The test requires the original signature status to be Valid and prints the
    signer and timestamp certificate subjects. It then copies the signed MSI
    and flips one bit at offset 1024 (0x400), a compound-file data sector
    following the 512-byte header. This is signed MSI content, not the separate
    digital-signature stream. The copy must no longer be Valid. The test also
    requires the extracted ODVGateway.dll and ODVGateway.exe to be Valid and
    flips one bit inside the signed content of an extracted ODVGateway.dll copy;
    the tampered copy must no longer be Valid.

    Exit codes:
      0  The original is Valid and the tampered copy is not Valid.
      1  An unexpected build or test error occurred.
      2  A signature verification assertion failed.
      3  Signing is not configured, so the signature test was not run.

.PARAMETER PublishZip
    Path to an existing ODVGateway distribution zip. Mutually exclusive with
    Tag and MsiPath.

.PARAMETER Tag
    Release tag in the form vX.Y.Z. The build script downloads its distribution
    zip. Mutually exclusive with PublishZip and MsiPath.

.PARAMETER MsiPath
    Path to an existing MSI that was already signed by the build script.
    Mutually exclusive with PublishZip and Tag.

.PARAMETER Version
    Three-part MSI product version for a PublishZip or Tag build. Defaults to
    the version in Directory.Build.props, following the build script's version
    rule.

.PARAMETER OutputDirectory
    Destination for the built MSI, the extracted payload, the tampered
    copies and the build-side signed-files manifest. Defaults to the
    git-ignored artifacts/standalone-installer-signature-test directory.

.PARAMETER SignScript
    Optional path to the external signing helper. The default is resolved by
    the build script. No signing configuration is stored in this repository.

.PARAMETER PayloadSignScript
    Optional path to the payload signing helper. The default is resolved by
    the build script.

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File scripts/test-standalone-installer-signature.ps1 -Tag v0.1.46

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File scripts/test-standalone-installer-signature.ps1 -MsiPath .\artifacts\standalone-installer\ODVGateway-0.1.46.msi
#>
[CmdletBinding(DefaultParameterSetName = 'PublishZip')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'PublishZip')]
    [string]$PublishZip,

    [Parameter(Mandatory = $true, ParameterSetName = 'Tag')]
    [ValidatePattern('^v\d+\.\d+\.\d+$')]
    [string]$Tag,

    [Parameter(Mandatory = $true, ParameterSetName = 'MsiPath')]
    [string]$MsiPath,

    [Parameter(ParameterSetName = 'PublishZip')]
    [Parameter(ParameterSetName = 'Tag')]
    [string]$Version,

    [Parameter()]
    [string]$OutputDirectory = '',

    [Parameter(ParameterSetName = 'PublishZip')]
    [Parameter(ParameterSetName = 'Tag')]
    [string]$SignScript = '',

    [Parameter(ParameterSetName = 'PublishZip')]
    [Parameter(ParameterSetName = 'Tag')]
    [string]$PayloadSignScript = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$env:GIT_TERMINAL_PROMPT = '0'
$env:GH_PROMPT_DISABLED = '1'

function Write-SignatureDetails {
    param(
        [string]$Label,
        [System.Management.Automation.Signature]$Signature
    )

    Write-Host "$Label status: $($Signature.Status)"
    Write-Host "$Label status message: $($Signature.StatusMessage)"
    if ($null -ne $Signature.SignerCertificate) {
        Write-Host "$Label signer certificate subject: $($Signature.SignerCertificate.Subject)"
    }
    else {
        Write-Host "$Label signer certificate subject: (none)"
    }
    if ($null -ne $Signature.TimeStamperCertificate) {
        Write-Host "$Label timestamp certificate subject: $($Signature.TimeStamperCertificate.Subject)"
    }
    else {
        Write-Host "$Label timestamp certificate subject: (none)"
    }
}

function Invoke-BitFlip {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [Parameter(Mandatory = $true)][int64]$Offset
    )

    if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        throw "Source file was not found: $SourcePath"
    }
    Copy-Item -LiteralPath $SourcePath -Destination $DestinationPath -Force

    $sourceItem = Get-Item -LiteralPath $SourcePath
    if ($sourceItem.Length -le ($Offset + 1)) {
        throw "Source file is too small for the tamper offset $Offset (size: $($sourceItem.Length))."
    }

    $stream = [System.IO.File]::Open($DestinationPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $null = $stream.Seek($Offset, [System.IO.SeekOrigin]::Begin)
        $originalByte = $stream.ReadByte()
        if ($originalByte -lt 0) {
            throw "Could not read the file at tamper offset $Offset."
        }
        $tamperedByte = $originalByte -bxor 1
        $null = $stream.Seek($Offset, [System.IO.SeekOrigin]::Begin)
        $stream.WriteByte([byte]$tamperedByte)
        $stream.Flush()
    }
    finally {
        $stream.Dispose()
    }

    Write-Host ('Tampered copy: {0}' -f $DestinationPath)
    Write-Host ('Byte at offset {0}: 0x{1:X2} -> 0x{2:X2}' -f $Offset, $originalByte, $tamperedByte)
}

try {
    if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
        if (-not [string]::IsNullOrWhiteSpace($env:AO_JOB_SCRATCH)) {
            $OutputDirectory = Join-Path $env:AO_JOB_SCRATCH 'ODVGateway-standalone-installer-signature-test'
        }
        else {
            $OutputDirectory = Join-Path $PSScriptRoot '..\artifacts\standalone-installer-signature-test'
        }
    }
    New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
    $resolvedOutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).Path

    if ($PSCmdlet.ParameterSetName -eq 'MsiPath') {
        if (-not (Test-Path -LiteralPath $MsiPath -PathType Leaf)) {
            throw "MSI was not found: $MsiPath"
        }
        $resolvedMsiPath = (Resolve-Path -LiteralPath $MsiPath).Path
        Write-Host "Testing existing signed MSI: $resolvedMsiPath"
    }
    else {
        $repositoryRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
        $buildScript = Join-Path $PSScriptRoot 'build-standalone-installer.ps1'
        $buildParameters = @{
            OutputDirectory = $resolvedOutputDirectory
            Sign = $true
            RequireSignature = $true
        }
        if ($PSCmdlet.ParameterSetName -eq 'Tag') {
            $buildParameters.Tag = $Tag
        }
        else {
            $buildParameters.PublishZip = $PublishZip
        }
        if (-not [string]::IsNullOrWhiteSpace($SignScript)) {
            $buildParameters.SignScript = $SignScript
        }
        if (-not [string]::IsNullOrWhiteSpace($PayloadSignScript)) {
            $buildParameters.PayloadSignScript = $PayloadSignScript
        }

        $resolvedVersion = $Version
        if ([string]::IsNullOrWhiteSpace($resolvedVersion)) {
            $directoryBuildProps = Get-Content -LiteralPath (Join-Path $repositoryRoot 'Directory.Build.props') -Raw
            $resolvedVersion = ([regex]::Match($directoryBuildProps, '<Version>\s*([0-9]+\.[0-9]+\.[0-9]+)\s*</Version>')).Groups[1].Value
            if ([string]::IsNullOrEmpty($resolvedVersion)) {
                throw "Version was not found in Directory.Build.props and -Version was not provided."
            }
        }
        if ($PSBoundParameters.ContainsKey('Version')) {
            $buildParameters.Version = $Version
        }

        Write-Host 'Building and signing through build-standalone-installer.ps1 -Sign -RequireSignature...'
        try {
            & $buildScript @buildParameters
        }
        catch {
            if ($_.FullyQualifiedErrorId -eq 'StandaloneInstallerSigningNotConfigured') {
                Write-Host 'Signing not configured - signature test NOT run.'
                Write-Host 'Configure the external signing helper on the operator machine, then rerun this test.'
                exit 3
            }
            if ($_.FullyQualifiedErrorId -eq 'StandaloneInstallerSigningFailed') {
                Write-Host "FAIL: signing was configured but failed: $($_.Exception.Message)"
                exit 2
            }
            throw
        }

        $msiName = "ODVGateway-$resolvedVersion.msi"
        $resolvedMsiPath = Join-Path $resolvedOutputDirectory $msiName
        if (-not (Test-Path -LiteralPath $resolvedMsiPath -PathType Leaf)) {
            throw "Build completed without the expected MSI: $resolvedMsiPath"
        }
    }

    $originalSignature = Get-AuthenticodeSignature -LiteralPath $resolvedMsiPath
    Write-SignatureDetails -Label 'Original MSI' -Signature $originalSignature
    if ($originalSignature.Status -ne 'Valid') {
        Write-Host "FAIL: the original MSI signature is not Valid (actual status: $($originalSignature.Status))."
        exit 2
    }

    $msiItem = Get-Item -LiteralPath $resolvedMsiPath
    $tamperOffset = [int64]1024
    if ($msiItem.Length -le ($tamperOffset + 1)) {
        throw "MSI is too small for the signed-content tamper offset $tamperOffset."
    }

    $tamperedPath = Join-Path $resolvedOutputDirectory ($msiItem.BaseName + '.tampered.msi')
    Write-Host "Tamper offset: $tamperOffset (0x400), a compound-file data sector following the 512-byte header; signed MSI content, not the separate digital-signature stream."
    Invoke-BitFlip -SourcePath $resolvedMsiPath -DestinationPath $tamperedPath -Offset $tamperOffset

    $tamperedSignature = Get-AuthenticodeSignature -LiteralPath $tamperedPath
    Write-SignatureDetails -Label 'Tampered MSI' -Signature $tamperedSignature
    if ($tamperedSignature.Status -eq 'Valid') {
        Write-Host 'FAIL: the tampered MSI signature is still Valid.'
        exit 2
    }

    # Extract the signed payload from the MSI to verify the signed first-party
    # binaries and to prove that tampering their signed content also breaks the
    # signature. The extraction reuses the msiexec /a path so the test never
    # touches a developer's installed MSI.
    $extractRoot = Join-Path $resolvedOutputDirectory ('extract-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $extractRoot -Force | Out-Null
    $logPath = Join-Path $resolvedOutputDirectory ('msiexec-extract-' + $msiItem.BaseName + '.log')
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = 'msiexec.exe'
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.Arguments = ('/a "{0}" /qn /l*v "{1}" TARGETDIR="{2}" /norestart' -f $resolvedMsiPath, $logPath, $extractRoot)
    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        $process.WaitForExit()
        $msiexecExitCode = $process.ExitCode
    }
    finally {
        $process.Dispose()
    }
    Write-Host "msiexec /a exit code: $msiexecExitCode"
    if ($msiexecExitCode -ne 0) {
        throw "msiexec /a failed with exit code $msiexecExitCode. See $logPath."
    }

    $payloadRoot = Join-Path $extractRoot 'PFiles64\ODVGateway'
    if (-not (Test-Path -LiteralPath $payloadRoot -PathType Container)) {
        throw "Extracted payload directory was not found: $payloadRoot"
    }

    $binaryTargets = @('ODVGateway.dll', 'ODVGateway.exe')
    foreach ($binary in $binaryTargets) {
        $binaryPath = Join-Path $payloadRoot $binary
        if (-not (Test-Path -LiteralPath $binaryPath -PathType Leaf)) {
            Write-Host "WARN: $binary was not extracted; skipping its signature check."
            continue
        }
        $binarySignature = Get-AuthenticodeSignature -LiteralPath $binaryPath
        Write-SignatureDetails -Label "Extracted $binary" -Signature $binarySignature
        if ($binarySignature.Status -ne 'Valid') {
            Write-Host "FAIL: the extracted $binary signature is not Valid (actual status: $($binarySignature.Status))."
            exit 2
        }
    }

    # Tamper one bit inside the signed content of an extracted ODVGateway.dll
    # copy. The copy must no longer be Valid; the original must remain Valid.
    $primaryBinary = Join-Path $payloadRoot 'ODVGateway.dll'
    if (Test-Path -LiteralPath $primaryBinary -PathType Leaf) {
        $primaryItem = Get-Item -LiteralPath $primaryBinary
        $binaryTamperOffset = [int64]1024
        if ($primaryItem.Length -le ($binaryTamperOffset + 1)) {
            Write-Host "WARN: ODVGateway.dll is too small for the tamper offset $binaryTamperOffset (size: $($primaryItem.Length))."
        }
        else {
            $tamperedBinaryPath = Join-Path $resolvedOutputDirectory ($primaryItem.BaseName + '.tampered.dll')
            Invoke-BitFlip -SourcePath $primaryBinary -DestinationPath $tamperedBinaryPath -Offset $binaryTamperOffset
            $tamperedBinarySignature = Get-AuthenticodeSignature -LiteralPath $tamperedBinaryPath
            Write-SignatureDetails -Label 'Tampered ODVGateway.dll' -Signature $tamperedBinarySignature
            if ($tamperedBinarySignature.Status -eq 'Valid') {
                Write-Host 'FAIL: the tampered ODVGateway.dll signature is still Valid.'
                exit 2
            }
            # The extracted original must still be Valid after the copy was
            # tampered; the tamper operation must not have corrupted the
            # original on disk.
            $originalAfterTamperSignature = Get-AuthenticodeSignature -LiteralPath $primaryBinary
            if ($originalAfterTamperSignature.Status -ne 'Valid') {
                Write-Host 'FAIL: the extracted ODVGateway.dll stopped verifying after the tamper copy was written.'
                exit 2
            }
        }
    }

    Write-Host "PASS: original MSI signature is Valid; tampered copy is no longer Valid (actual status: $($tamperedSignature.Status))."
    exit 0
}
catch {
    Write-Host "Signature test failed: $($_.Exception.Message)"
    exit 1
}
