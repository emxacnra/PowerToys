<#
.SYNOPSIS
Selective Release/Debug build for PowerToys Custom (core + 8 selected modules only).
#>
param (
    [string]$Platform = 'x64',
    [string]$Configuration = 'Release',
    [switch]$BuildInstaller
)

$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
$repoRoot = $ScriptDir
while ($repoRoot -and -not (Test-Path (Join-Path $repoRoot 'PowerToys.slnx'))) {
    $parent = Split-Path -Parent $repoRoot
    if ($parent -eq $repoRoot) { throw 'Could not find PowerToys repository root.' }
    $repoRoot = $parent
}

Set-Variable -Name RepoRoot -Value $repoRoot -Scope Script -Force
. "$PSScriptRoot\build-common.ps1"

if (-not (Ensure-VsDevEnvironment)) { exit 1 }

# Restore packages.config if nuget.exe is available
$nugetCmd = Get-Command nuget -ErrorAction SilentlyContinue
$rootPackagesConfig = Join-Path $repoRoot 'packages.config'
if ($nugetCmd -and (Test-Path $rootPackagesConfig)) {
    Write-Host "[BUILD-CUSTOM] Restoring root packages.config..."
    & $nugetCmd.Source restore $rootPackagesConfig -ConfigFile (Join-Path $repoRoot 'NuGet.config') -PackagesDirectory (Join-Path $repoRoot 'packages') -NonInteractive
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

Write-Host "[BUILD-CUSTOM] Restoring PowerToys.slnx ($Platform | $Configuration)..."
RestoreThenBuild 'PowerToys.slnx' '/p:BuildTests=false /p:SkipCppCodeAnalysis=true' $Platform $Configuration $true

$ProjectsToBuild = @(
    '.\src\runner\runner.vcxproj',
    '.\src\ActionRunner\actionRunner.vcxproj',
    '.\src\settings-ui\Settings.UI\PowerToys.Settings.csproj',
    '.\src\settings-ui\QuickAccess.UI\PowerToys.QuickAccess.csproj',
    '.\src\modules\powerdisplay\PowerDisplayModuleInterface\PowerDisplayModuleInterface.vcxproj',
    '.\src\modules\powerdisplay\PowerDisplay\PowerDisplay.csproj',
    '.\src\modules\fancyzones\FancyZonesModuleInterface\FancyZonesModuleInterface.vcxproj',
    '.\src\modules\fancyzones\FancyZones\FancyZones.vcxproj',
    '.\src\modules\fancyzones\editor\FancyZonesEditor\FancyZonesEditor.csproj',
    '.\src\modules\alwaysontop\AlwaysOnTopModuleInterface\AlwaysOnTopModuleInterface.vcxproj',
    '.\src\modules\alwaysontop\AlwaysOnTop\AlwaysOnTop.vcxproj',
    '.\src\modules\MouseUtils\FindMyMouse\FindMyMouse.vcxproj',
    '.\src\modules\LightSwitch\LightSwitchModuleInterface\LightSwitchModuleInterface.vcxproj',
    '.\src\modules\LightSwitch\LightSwitchService\LightSwitchService.vcxproj',
    '.\src\modules\peek\peek\peek.vcxproj',
    '.\src\modules\peek\Peek.UI\Peek.UI.csproj',
    '.\src\modules\GrabAndMove\GrabAndMoveModuleInterface\GrabAndMoveModuleInterface.vcxproj',
    '.\src\modules\GrabAndMove\GrabAndMove\GrabAndMove.vcxproj',
    '.\src\modules\NewPlus\NewShellExtensionContextMenu\NewShellExtensionContextMenu.vcxproj'
)

$ExtraArgs = "/m /p:SolutionDir=$repoRoot\ /p:BuildTests=false /p:SkipCppCodeAnalysis=true /p:CIBuild=true"
foreach ($proj in $ProjectsToBuild) {
    Write-Host ("[BUILD-CUSTOM] Building {0}..." -f $proj)
    RunMSBuild $proj $ExtraArgs $Platform $Configuration
}

Write-Host "[BUILD-CUSTOM] All selected projects built successfully."

if ($BuildInstaller) {
    Write-Host "[BUILD-CUSTOM] Building WiX v5 per-user installer..."

    if (-not $env:NUGET_PACKAGES) {
        $env:NUGET_PACKAGES = Join-Path $env:USERPROFILE '.nuget\packages'
    }
    New-Item -ItemType Directory -Path $env:NUGET_PACKAGES -Force | Out-Null

    $installerPackagesDir = Join-Path $repoRoot 'installer\packages'
    $caPackagesConfig = Join-Path $repoRoot 'installer\PowerToysSetupCustomActionsVNext\packages.config'
    if ($nugetCmd -and (Test-Path $caPackagesConfig)) {
        & $nugetCmd.Source restore $caPackagesConfig -ConfigFile (Join-Path $repoRoot 'NuGet.config') -PackagesDirectory $installerPackagesDir -NonInteractive
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    }

    RunMSBuild 'installer\PowerToysSetup.slnx' '/p:CIBuild=true /t:restore /p:RestorePackagesConfig=true' $Platform $Configuration

    foreach ($pkg in @('WixToolset.WcaUtil', 'WixToolset.DUtil')) {
        $lowerPkg = $pkg.ToLowerInvariant()
        $targetDir = Join-Path $env:NUGET_PACKAGES "$lowerPkg\5.0.2"
        $sourceDir = Join-Path $installerPackagesDir "$pkg.5.0.2"
        if (-not (Test-Path $targetDir) -and (Test-Path $sourceDir)) {
            Write-Host "[BUILD-CUSTOM] Copying $pkg.5.0.2 to $targetDir"
            New-Item -ItemType Directory -Path (Split-Path -Parent $targetDir) -Force | Out-Null
            Copy-Item -Path $sourceDir -Destination $targetDir -Recurse -Force
        }
    }

    Write-Host "[BUILD-CUSTOM] Harvesting installer file components..."
    & (Join-Path $repoRoot 'installer\PowerToysSetupVNext\generateAllFileComponents.ps1') -platform $Platform
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    try {
        RunMSBuild 'installer\PowerToysSetup.slnx' '/m /t:PowerToysInstallerVNext /p:PerUser=true /p:CIBuild=true /p:SkipCppCodeAnalysis=true /p:RunBuildEvents=false' $Platform $Configuration

        $userSetupDir = Join-Path $repoRoot "installer\PowerToysSetupVNext\$Platform\$Configuration\UserSetup"
        $msiEnUsDir = Join-Path $userSetupDir 'en-us'
        if (Test-Path $msiEnUsDir) {
            Get-ChildItem -Path $msiEnUsDir -Filter *.msi | Move-Item -Destination $userSetupDir -Force
        }

        RunMSBuild 'installer\PowerToysSetup.slnx' '/m /t:PowerToysBootstrapperVNext /p:PerUser=true /p:CIBuild=true /p:SkipCppCodeAnalysis=true /p:RunBuildEvents=false' $Platform $Configuration
    } finally {
        & git -C $repoRoot checkout -- installer/PowerToysSetupVNext/*.wxs
    }
    Write-Host "[BUILD-CUSTOM] Installer build completed."
}
