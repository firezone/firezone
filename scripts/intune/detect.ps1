# Intune detection script for the Firezone GUI Client.
#
# Finds Firezone by the MSI's UpgradeCode, because the ProductCode changes with
# every release, including those the Client installs when it updates itself.
# Reports Firezone as installed if any version at or above `$MinimumVersion` is.
# `New-FirezoneIntuneApp.ps1` sets it to the version it deploys.

$MinimumVersion = [version]'0.0.0'
$UpgradeCode = '{8AEF9B86-7239-57FE-9F44-5E8928AAA545}'

function Get-ComProperty($Object, [string]$Name, [object[]]$Arguments) {
    $Object.GetType().InvokeMember($Name, 'GetProperty', $null, $Object, $Arguments)
}

$installer = New-Object -ComObject WindowsInstaller.Installer
$products = Get-ComProperty $installer 'RelatedProducts' @($UpgradeCode)
for ($i = 0; $i -lt (Get-ComProperty $products 'Count'); $i++) {
    $productCode = Get-ComProperty $products 'Item' @($i)
    $version = Get-ComProperty $installer 'ProductInfo' @($productCode, 'VersionString')
    if ([version]$version -ge $MinimumVersion) {
        Write-Output "Firezone $version is installed"
        exit 0
    }
}
exit 1
