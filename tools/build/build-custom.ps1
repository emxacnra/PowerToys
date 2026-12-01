<#
.SYNOPSIS
Selective Release/Debug build for PowerToys Custom (core + 8 selected modules only).
#>
param (
    [string]$Platform = 'x64',
    [string]$Configuration = 'Release'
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
