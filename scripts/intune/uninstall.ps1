# Uninstalls every installed version of the Firezone GUI Client.
#
# Finds them by the MSI's UpgradeCode, because the ProductCode changes with
# every release, including those the Client installs when it updates itself.

$UpgradeCode = '{8AEF9B86-7239-57FE-9F44-5E8928AAA545}'

function Get-ComProperty($Object, [string]$Name, [object[]]$Arguments) {
    $Object.GetType().InvokeMember($Name, 'GetProperty', $null, $Object, $Arguments)
}

$installer = New-Object -ComObject WindowsInstaller.Installer
$products = Get-ComProperty $installer 'RelatedProducts' @($UpgradeCode)
$productCodes = @(for ($i = 0; $i -lt (Get-ComProperty $products 'Count'); $i++) {
    Get-ComProperty $products 'Item' @($i)
})

$exitCode = 0
foreach ($productCode in $productCodes) {
    $msiexec = Start-Process msiexec.exe -ArgumentList '/x', $productCode, '/qn', '/norestart' -Wait -PassThru
    Write-Output "Uninstalling $productCode exited with $($msiexec.ExitCode)"
    if ($msiexec.ExitCode -ne 0) {
        $exitCode = $msiexec.ExitCode
    }
}
exit $exitCode
