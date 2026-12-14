#Requires -Modules Microsoft.Graph.Authentication

<#
.SYNOPSIS
Adds the Firezone GUI Client to Intune as one Win32 app per architecture.

If this script already added an app for an architecture, the new one supersedes it,
so running it again with a newer version rolls that version out.

.EXAMPLE
./New-FirezoneIntuneApp.ps1 -GroupId 00000000-0000-0000-0000-000000000000
#>
param(
    # The GUI Client version to deploy. Defaults to the latest release.
    [string]$Version,
    # The ID of an Entra group to assign the apps to as Required.
    [string]$GroupId
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Invoke-Graph([string]$Method, [string]$Uri, $Body) {
    Invoke-MgGraphRequest -Method $Method -Uri "beta/$Uri" -Body ($Body | ConvertTo-Json -Depth 10) -ContentType 'application/json'
}

function Get-PreviousApp([string]$Notes) {
    $uri = "beta/deviceAppManagement/mobileApps?`$filter=isof('microsoft.graph.win32LobApp')"
    $apps = while ($uri) {
        $page = Invoke-MgGraphRequest -Uri $uri
        $page.value
        $uri = $page.'@odata.nextLink'
    }
    $apps | Where-Object { $_.notes -eq $Notes -and $_.committedContentVersion } |
        Sort-Object createdDateTime | Select-Object -Last 1
}

function Wait-FileState([string]$Uri, [string]$State) {
    while ($true) {
        $file = Invoke-MgGraphRequest -Uri "beta/$Uri"
        switch ($file.uploadState) {
            "${State}Success" { return $file }
            "${State}Pending" { Start-Sleep -Seconds 2 }
            default { throw "Upload of $Uri failed: $($file.uploadState)" }
        }
    }
}

if (-not $Version) {
    $releases = Invoke-RestMethod 'https://api.github.com/repos/firezone/firezone/releases?per_page=100'
    $tag = ($releases | Where-Object { -not $_.draft -and $_.tag_name -like 'gui-client-*' } | Select-Object -First 1).tag_name
    $Version = $tag -replace '^gui-client-', ''
}
$tag = "gui-client-$Version"

$detection = Invoke-RestMethod "https://raw.githubusercontent.com/firezone/firezone/$tag/scripts/intune/detect.ps1"
$detection = $detection.Replace("[version]'0.0.0'", "[version]'$Version'")

Connect-MgGraph -Scopes 'DeviceManagementApps.ReadWrite.All' -NoWelcome

$architectures = [ordered]@{ x86_64 = 'x64'; aarch64 = 'arm64' }
foreach ($arch in $architectures.Keys) {
    $notes = "Managed by New-FirezoneIntuneApp.ps1 ($arch)"
    $previous = Get-PreviousApp $notes
    $name = "firezone-client-gui-windows_${Version}_$arch.intunewin"
    $package = Join-Path ([IO.Path]::GetTempPath()) $name
    $content = "$package.content"
    Write-Output "==> Downloading $name..."
    Invoke-WebRequest "https://github.com/firezone/firezone/releases/download/$tag/$name" -OutFile $package -UseBasicParsing

    # A `.intunewin` is a zip of the encrypted content and the metadata Intune needs to decrypt it.
    $zip = [IO.Compression.ZipFile]::OpenRead($package)
    try {
        $reader = [IO.StreamReader]::new($zip.GetEntry('IntuneWinPackage/Metadata/Detection.xml').Open())
        $info = ([xml]$reader.ReadToEnd()).ApplicationInfo
        $reader.Dispose()
        [IO.Compression.ZipFileExtensions]::ExtractToFile($zip.GetEntry("IntuneWinPackage/Contents/$($info.FileName)"), $content, $true)
    }
    finally {
        $zip.Dispose()
    }

    Write-Output "==> Creating the Win32 app..."
    $app = Invoke-Graph POST 'deviceAppManagement/mobileApps' @{
        '@odata.type'                  = '#microsoft.graph.win32LobApp'
        displayName                    = "Firezone ($($architectures[$arch]))"
        description                    = 'Firezone GUI Client'
        publisher                      = 'Firezone'
        displayVersion                 = $Version
        informationUrl                 = 'https://www.firezone.dev/kb/install/windows'
        notes                          = $notes
        fileName                       = $name
        setupFilePath                  = $info.SetupFile
        installCommandLine             = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File install.ps1'
        uninstallCommandLine           = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File uninstall.ps1'
        installExperience              = @{ runAsAccount = 'system'; deviceRestartBehavior = 'basedOnReturnCode' }
        allowedArchitectures           = $architectures[$arch]
        minimumSupportedWindowsRelease = '1607'
        returnCodes                    = @(
            @{ returnCode = 0; type = 'success' }
            @{ returnCode = 1707; type = 'success' }
            @{ returnCode = 3010; type = 'softReboot' }
            @{ returnCode = 1641; type = 'hardReboot' }
            @{ returnCode = 1618; type = 'retry' }
        )
        rules                          = @(@{
                '@odata.type'         = '#microsoft.graph.win32LobAppPowerShellScriptRule'
                ruleType              = 'detection'
                scriptContent         = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($detection))
                enforceSignatureCheck = $false
                runAs32Bit            = $false
                operationType         = 'notConfigured'
                operator              = 'notConfigured'
            })
    }

    Write-Output "==> Uploading the package..."
    $appUri = "deviceAppManagement/mobileApps/$($app.id)"
    $contentVersion = Invoke-Graph POST "$appUri/microsoft.graph.win32LobApp/contentVersions" @{}
    $filesUri = "$appUri/microsoft.graph.win32LobApp/contentVersions/$($contentVersion.id)/files"
    $file = Invoke-Graph POST $filesUri @{
        '@odata.type' = '#microsoft.graph.mobileAppContentFile'
        name          = $info.FileName
        size          = [long]$info.UnencryptedContentSize
        sizeEncrypted = (Get-Item $content).Length
        isDependency  = $false
    }
    $fileUri = "$filesUri/$($file.id)"
    $file = Wait-FileState $fileUri 'azureStorageUriRequest'
    $null = Invoke-WebRequest $file.azureStorageUri -Method Put -InFile $content -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } -UseBasicParsing

    $encryption = $info.EncryptionInfo
    $null = Invoke-Graph POST "$fileUri/commit" @{
        fileEncryptionInfo = @{
            encryptionKey        = $encryption.EncryptionKey
            macKey               = $encryption.MacKey
            initializationVector = $encryption.InitializationVector
            mac                  = $encryption.Mac
            profileIdentifier    = $encryption.ProfileIdentifier
            fileDigest           = $encryption.FileDigest
            fileDigestAlgorithm  = $encryption.FileDigestAlgorithm
        }
    }
    $null = Wait-FileState $fileUri 'commitFile'
    $null = Invoke-Graph PATCH $appUri @{
        '@odata.type'           = '#microsoft.graph.win32LobApp'
        committedContentVersion = $contentVersion.id
    }
    Remove-Item $package, $content

    if ($previous) {
        Write-Output "==> Superseding $($previous.displayName) $($previous.displayVersion)..."
        # Intune allows at most 11 apps in a supersedence graph, so only the newest two stay linked.
        $null = Invoke-MgGraphRequest -Method POST -Uri "beta/deviceAppManagement/mobileApps/$($previous.id)/updateRelationships" -Body '{"relationships":[]}' -ContentType 'application/json'
        $null = Invoke-Graph POST "$appUri/updateRelationships" @{
            relationships = @(@{
                    '@odata.type'    = '#microsoft.graph.mobileAppSupersedence'
                    supersedenceType = 'update'
                    targetId         = $previous.id
                })
        }
    }

    if ($GroupId) {
        Write-Output "==> Assigning to group $GroupId as Required..."
        $null = Invoke-Graph POST "$appUri/assign" @{
            mobileAppAssignments = @(@{
                    '@odata.type' = '#microsoft.graph.mobileAppAssignment'
                    intent        = 'required'
                    target        = @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = $GroupId }
                })
        }
    }
    Write-Output "==> Created $($app.displayName) $Version ($($app.id))"
}
