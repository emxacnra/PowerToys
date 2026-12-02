[CmdletBinding()]
Param(
    [Parameter(Mandatory = $True, Position = 1)]
    [string]$platform
)

$ErrorActionPreference = 'Stop'
$originalWxs = @{}
trap {
    foreach ($path in $originalWxs.Keys) {
        [IO.File]::WriteAllBytes($path, $originalWxs[$path])
    }
    throw $_
}

. "$PSScriptRoot\InstallerMedia.ps1"
$fileListRoots = @{}
$installerFiles = [Collections.Generic.List[object]]::new()

Function Generate-FileList() {
    [CmdletBinding()]
    Param(
        # Can be multiple files separated by ; as long as they're on the same directory
        [Parameter(Mandatory = $True, Position = 1)]
        [AllowEmptyString()]
        [string]$fileDepsJson,
        [Parameter(Mandatory = $True, Position = 2)]
        [string]$fileListName,
        [Parameter(Mandatory = $True, Position = 3)]
        [string]$wxsFilePath,
        # If there is no deps.json file, just pass path to files
        [Parameter(Mandatory = $False, Position = 4)]
        [string]$depsPath,
        # launcher plugins are being loaded into launcher process,
        # so there are some additional dependencies to skip
        [Parameter(Mandatory = $False, Position = 5)]
        [bool]$isLauncherPlugin
    )

    $fileWxs = Get-Content $wxsFilePath;

    $fileExclusionList = @("*.pdb", "*.lastcodeanalysissucceeded", "createdump.exe", "powertoys.exe")

    if ($fileListName -eq "BaseApplicationsFiles") {
        # Project references copy these WinUI apphost files into the output root.
        # WinUI3ApplicationsFiles harvests the complete apps from WinUI3Apps.
        $fileExclusionList += @(
            "PowerToys.ImageResizer.exe",
            "PowerToys.ImageResizer.deps.json",
            "PowerToys.ImageResizer.runtimeconfig.json",
            "PowerToys.ColorPickerUI.exe",
            "PowerToys.ColorPickerUI.deps.json",
            "PowerToys.ColorPickerUI.runtimeconfig.json",
            "PowerToys.WorkspacesLauncherUI.exe",
            "PowerToys.WorkspacesLauncherUI.deps.json",
            "PowerToys.WorkspacesLauncherUI.runtimeconfig.json"
        )
    }

    # *.winmd: WinRT metadata for the Windows App SDK AI APIs (Phi Silica, Imaging, etc.). The AI
    # runtime resolves these from the app directory at runtime, so they must ship with the product.
    # Without them GetReadyState() reports NotReady and EnsureReadyAsync() fails with
    # RO_E_METADATA_NAME_NOT_FOUND (0x8000000F). The build already emits them into the app output
    # (e.g. WinUI3Apps); they were previously dropped here because the harvest didn't include them.
    $fileInclusionList = @("*.dll", "*.exe", "*.json", "*.msix", "*.png", "*.gif", "*.mp4", "*.ico", "*.cur", "*.svg", "index.html", "monaco.js", "monaco.css", "codicon.ttf", "editor.worker.js", "*.pri", "*.yml", "*.winmd")

    # MFC DLLs leak into the output via WindowsAppSDKSelfContained but no PowerToys binary imports them.
    # Verified with dumpbin /dependents across all 2176 binaries — zero consumers.
    $fileExclusionList += @("mfc140.dll", "mfc140u.dll", "mfcm140.dll", "mfcm140u.dll")

    # Microsoft.CommandPalette.Extensions.winmd already has a dedicated WiX component
    # (Microsoft_CommandPalette_Extensions_winmd in BaseApplications.wxs, placed in WinUI3Apps for
    # CmdPal's WinRT resolution). Exclude it from the generic *.winmd harvest so it isn't declared
    # by two components (WIX ICE30 "installed by two different components" breaks ref-counting).
    $fileExclusionList += @("Microsoft.CommandPalette.Extensions.winmd")

    $dllsToIgnore = @("System.CodeDom.dll", "WindowsBase.dll")

    if ($fileDepsJson -eq [string]::Empty) {
        $fileDepsRoot = $depsPath
    } else {
        $multipleDepsJson = $fileDepsJson.Split(";")

        foreach ( $singleDepsJson in $multipleDepsJson )
        {

            $fileDepsRoot = (Get-ChildItem $singleDepsJson).Directory.FullName
            $depsJson = Get-Content $singleDepsJson | ConvertFrom-Json

            $runtimeList = ([array]$depsJson.targets.PSObject.Properties)[-1].Value.PSObject.Properties | Where-Object {
                $_.Name -match "runtimepack.*Runtime"
            };

            $runtimeList | ForEach-Object {
                $_.Value.PSObject.Properties.Value | ForEach-Object {
                    $fileExclusionList += $_.PSObject.Properties.Name
                }
            }
        }
    }

    $fileExclusionList = $fileExclusionList | Where-Object {$_ -notin $dllsToIgnore}

    if ($isLauncherPlugin -eq $True) {
        $fileInclusionList += @("*.deps.json")
        $fileExclusionList += @("Ijwhost.dll", "PowerToys.Common.UI.dll", "PowerToys.GPOWrapper.dll", "PowerToys.GPOWrapperProjection.dll", "PowerToys.PowerLauncher.Telemetry.dll", "PowerToys.ManagedCommon.dll", "PowerToys.Settings.UI.Lib.dll", "Wox.Infrastructure.dll", "Wox.Plugin.dll")
    }

    $fileList = Get-ChildItem $fileDepsRoot -Include $fileInclusionList -Exclude $fileExclusionList -File -Name
    $fileListRoots[$fileListName] = $fileDepsRoot

    $fileWxs = $fileWxs -replace "<\?define $([regex]::Escape($fileListName))=.*?\?>", "<?define $fileListName=$($fileList -join ';')?>"

    Set-Content -Path $wxsFilePath -Value $fileWxs
}

Function Generate-FileComponents() {
    [CmdletBinding()]
    Param(
        [Parameter(Mandatory = $True, Position = 1)]
        [string]$fileListName,
        [Parameter(Mandatory = $True, Position = 2)]
        [string]$wxsFilePath
    )

    $wxsFile = Get-Content $wxsFilePath;

    $wxsFile | ForEach-Object {
        if ($_ -match "(<?define $fileListName=)(.*)\?>") {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'fileList',
            Justification = 'variable is used in another scope')]

            $fileList = $matches[2] -split ';' | Where-Object { $_ -ne '' }
            return
        }
    }

    if ($null -eq $fileList -or $fileList.Count -eq 0) {
        # No files to generate components for — leave placeholder intact
        return
    }

    $componentId = "$($fileListName)_Component"

    $componentDefs = "`r`n"
    $componentDefs +=
    @"
            <Component Id="$($componentId)" Guid="$((New-Guid).ToString().ToUpper())">
              <RegistryKey Root="`$(var.RegistryScope)" Key="Software\Classes\powertoys\components">
                <RegistryValue Type="string" Name="$($componentId)" Value="" KeyPath="yes"/>
              </RegistryKey>`r`n
"@

    foreach ($file in $fileList) {
        $fileTmp = $file -replace "-", "_"
        $fileTmp = $fileTmp -replace "[^A-Za-z0-9_.]", "_"
        if ($fileTmp -match "^[^A-Za-z_]") { $fileTmp = "_$fileTmp" }
        $installerFiles.Add([pscustomobject]@{
            Id = "$($fileListName)_File_$($fileTmp)"
            Component = $componentId
            SourcePath = Join-Path $fileListRoots[$fileListName] $file
            WxsPath = $wxsFilePath
        })
        $componentDefs +=
    @"
              <File Id="$($fileListName)_File_$($fileTmp)" Source="`$(var.$($fileListName)Path)\$($file)" />`r`n
"@
    }

    $componentDefs +=
    @"
            </Component>`r`n
"@

    $wxsFile = $wxsFile -replace "\s+(<!--$($fileListName)_Component_Def-->)", $componentDefs

    $componentRef =
    @"
            <ComponentRef Id="$($componentId)" />
"@

    $wxsFile = $wxsFile -replace "\s+(</ComponentGroup>)", "$componentRef`r`n    </ComponentGroup>"

    Set-Content -Path $wxsFilePath -Value $wxsFile
}

# A failed harvest never reaches the MSI post-build template restore.
foreach ($file in (Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.wxs' -File)) {
    $originalWxs[$file.FullName] = [IO.File]::ReadAllBytes($file.FullName)
}

if ($platform -ceq "arm64") {
    $platform = "ARM64"
}

# BaseApplications
Generate-FileList -fileDepsJson "" -fileListName BaseApplicationsFiles -wxsFilePath $PSScriptRoot\BaseApplications.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release"
Generate-FileComponents -fileListName "BaseApplicationsFiles" -wxsFilePath $PSScriptRoot\BaseApplications.wxs

# Light Switch CLI translations can arrive after the English resources. Harvest only
# available satellites, including System.CommandLine's neutral language directories.
$resourcesWxsPath = Join-Path $PSScriptRoot 'Resources.wxs'
$resourcesWxs = Get-Content -LiteralPath $resourcesWxsPath -Raw
$localizedLanguages = [regex]::Match($resourcesWxs, '<\?define LocLanguageList\s*=\s*([^?]+)\?>').Groups[1].Value.Trim().Split(';')
$releaseDirectory = Join-Path $PSScriptRoot "..\..\$platform\Release"
$cliSatellites = foreach ($assembly in @('PowerToys.LightSwitch.Cli.resources.dll', 'System.CommandLine.resources.dll')) {
    Get-ChildItem -Path (Join-Path $releaseDirectory "*\$assembly") -File -ErrorAction SilentlyContinue
}
$resourceDirectories = ''
$resourceComponents = ''
foreach ($culture in ($cliSatellites | Group-Object { $_.Directory.Name } | Sort-Object Name)) {
    $language = $culture.Name
    $idSafeLanguage = $language -replace '-', '_'
    $directoryId = "Resource$($idSafeLanguage)INSTALLFOLDER"
    # The existing pipeline-only resource block already declares these directories.
    $directory = @"
    <DirectoryRef Id="INSTALLFOLDER">
      <Directory Id="$directoryId" Name="$language" />
    </DirectoryRef>
"@
    if ($language -in $localizedLanguages) {
        $directory = "<?ifndef env.IsPipeline?>`r`n$directory`r`n<?endif?>"
    }
    $resourceDirectories += "$directory`r`n"
    foreach ($satellite in $culture.Group) {
        $componentId = "LightSwitchCli_$($idSafeLanguage)_$($satellite.BaseName)"
        $resourceComponents += @"
      <Component Id="$componentId" Directory="$directoryId" Guid="$((New-Guid).ToString().ToUpper())">
        <RegistryKey Root="`$(var.RegistryScope)" Key="Software\Classes\powertoys\components">
          <RegistryValue Type="string" Name="$componentId" Value="" KeyPath="yes" />
        </RegistryKey>
        <File Id="$($componentId)_File" Source="`$(var.BinDir)$language\$($satellite.Name)" />
        <RemoveFolder Id="$($componentId)_Folder" Directory="$directoryId" On="uninstall" />
      </Component>
"@
    }
}
$resourcesWxs = $resourcesWxs.Replace('<!--LightSwitchCliResourceDirectories-->', $resourceDirectories)
$resourcesWxs = $resourcesWxs.Replace('<!--LightSwitchCliResourceComponents-->', $resourceComponents)
Set-Content -LiteralPath $resourcesWxsPath -Value $resourcesWxs

#WinUI3Applications
Generate-FileList -fileDepsJson "" -fileListName WinUI3ApplicationsFiles -wxsFilePath $PSScriptRoot\WinUI3Applications.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps"

Generate-FileComponents -fileListName "WinUI3ApplicationsFiles" -wxsFilePath $PSScriptRoot\WinUI3Applications.wxs

# Light Switch Service
Generate-FileList -fileDepsJson "" -fileListName LightSwitchFiles -wxsFilePath $PSScriptRoot\LightSwitch.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\LightSwitchService"
Generate-FileComponents -fileListName "LightSwitchFiles" -wxsFilePath $PSScriptRoot\LightSwitch.wxs

#New+
Generate-FileList -fileDepsJson "" -fileListName NewPlusAssetsFiles -wxsFilePath $PSScriptRoot\NewPlus.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps\Assets\NewPlus"
Generate-FileComponents -fileListName "NewPlusAssetsFiles" -wxsFilePath $PSScriptRoot\NewPlus.wxs

#Peek
Generate-FileList -fileDepsJson "" -fileListName PeekAssetsFiles -wxsFilePath $PSScriptRoot\Peek.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps\Assets\Peek\"
Generate-FileComponents -fileListName "PeekAssetsFiles" -wxsFilePath $PSScriptRoot\Peek.wxs

#PowerDisplay
Generate-FileList -fileDepsJson "" -fileListName PowerDisplayAssetsFiles -wxsFilePath $PSScriptRoot\PowerDisplay.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps\Assets\PowerDisplay\"
Generate-FileComponents -fileListName "PowerDisplayAssetsFiles" -wxsFilePath $PSScriptRoot\PowerDisplay.wxs

#Settings
Generate-FileList -fileDepsJson "" -fileListName SettingsV2AssetsFiles -wxsFilePath $PSScriptRoot\Settings.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps\Assets\Settings\"
Generate-FileList -fileDepsJson "" -fileListName SettingsV2AssetsModulesFiles -wxsFilePath $PSScriptRoot\Settings.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps\Assets\Settings\Modules\"
Generate-FileList -fileDepsJson "" -fileListName SettingsV2OOBEAssetsModulesFiles -wxsFilePath $PSScriptRoot\Settings.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps\Assets\Settings\Modules\OOBE\"
Generate-FileList -fileDepsJson "" -fileListName SettingsV2OOBEWelcomeAssetsFiles -wxsFilePath $PSScriptRoot\Settings.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps\Assets\Settings\Modules\OOBE\Welcome\"
Generate-FileList -fileDepsJson "" -fileListName SettingsV2OOBEAssetsFluentIconsFiles -wxsFilePath $PSScriptRoot\Settings.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps\Assets\Settings\Icons\"
Generate-FileList -fileDepsJson "" -fileListName SettingsV2IconsModelsFiles -wxsFilePath $PSScriptRoot\Settings.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps\Assets\Settings\Icons\Models\"
Generate-FileList -fileDepsJson "" -fileListName SettingsV2AssetsCmdPalFiles -wxsFilePath $PSScriptRoot\Settings.wxs -depsPath "$PSScriptRoot..\..\..\$platform\Release\WinUI3Apps\Assets\Settings\CmdPal\"
Generate-FileComponents -fileListName "SettingsV2AssetsFiles" -wxsFilePath $PSScriptRoot\Settings.wxs
Generate-FileComponents -fileListName "SettingsV2AssetsModulesFiles" -wxsFilePath $PSScriptRoot\Settings.wxs
Generate-FileComponents -fileListName "SettingsV2OOBEAssetsModulesFiles" -wxsFilePath $PSScriptRoot\Settings.wxs
Generate-FileComponents -fileListName "SettingsV2OOBEWelcomeAssetsFiles" -wxsFilePath $PSScriptRoot\Settings.wxs
Generate-FileComponents -fileListName "SettingsV2OOBEAssetsFluentIconsFiles" -wxsFilePath $PSScriptRoot\Settings.wxs
Generate-FileComponents -fileListName "SettingsV2IconsModelsFiles" -wxsFilePath $PSScriptRoot\Settings.wxs
Generate-FileComponents -fileListName "SettingsV2AssetsCmdPalFiles" -wxsFilePath $PSScriptRoot\Settings.wxs

Set-InstallerMedia -Files $installerFiles.ToArray() -ProductWxsPath "$PSScriptRoot\Product.wxs" -ManifestPath "$PSScriptRoot\obj\InstallerMedia.json"
