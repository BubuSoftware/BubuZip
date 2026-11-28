#Requires -Version 7.0
param(
    [Parameter(Mandatory)][string]$MsiPath,
    [Parameter(Mandatory)][string]$UpgradeMsiPath,
    [Parameter(Mandatory)][string]$PublishDirectory
)
$ErrorActionPreference = 'Stop'
# This test deliberately installs products and seeds HKCU registrations. Use only an ephemeral runner.
if ($env:GITHUB_ACTIONS -ne 'true' -or !$env:RUNNER_TEMP) { throw 'MSI lifecycle tests require an ephemeral GitHub Actions runner.' }
$msi = (Resolve-Path -LiteralPath $MsiPath).ProviderPath
$upgrade = (Resolve-Path -LiteralPath $UpgradeMsiPath).ProviderPath
$publish = (Resolve-Path -LiteralPath $PublishDirectory).ProviderPath
$installer = New-Object -ComObject WindowsInstaller.Installer
function Get-ProductCode([string]$path) {
    $db = $installer.OpenDatabase($path, 0)
    $view = $db.OpenView('SELECT `Value` FROM `Property` WHERE `Property` = ''ProductCode''')
    [void]$view.Execute()
    $record = $view.Fetch()
    $code = $record.StringData(1)
    [void]$view.Close()
    [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($record)
    [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
    [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($db)
    return $code
}
function Run-Msi([string]$arguments, [string]$name) {
    $log = Join-Path $env:RUNNER_TEMP "bubuzip-msi-$name.log"
    $process = Start-Process -FilePath (Join-Path $env:WINDIR 'System32/msiexec.exe') `
        -ArgumentList "$arguments /qn /norestart /l*v `"$log`"" -WindowStyle Hidden -PassThru -Wait
    if ($process.ExitCode -notin @(0, 3010)) {
        Get-Content -LiteralPath $log -Tail 80
        throw "MSI $name failed: $($process.ExitCode). Log: $log"
    }
}
$product = Get-ProductCode $msi
$nextProduct = Get-ProductCode $upgrade
if ($product -eq $nextProduct) { throw 'Upgrade fixture must have a new ProductCode.' }
function Get-Arp([string]$code) {
    foreach ($hive in @('HKCU', 'HKLM')) {
        $key = "${hive}:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$code"
        if (Test-Path -LiteralPath $key) { Get-ItemProperty -LiteralPath $key }
    }
}
foreach ($key in @('HKCU:\Software\BubuZip\Installer', 'HKCU:\Software\BubuZip\Capabilities',
                   'HKCU:\Software\BubuZip\ModernMenu', 'HKCU:\Software\Classes\BubuZip.Archive',
                   'HKCU:\Software\Classes\*\shell\BubuZip', 'HKCU:\Software\Classes\Directory\shell\BubuZip')) {
    if (Test-Path -LiteralPath $key) { throw "Existing integration in test environment: $key" }
}
$directory = Join-Path $env:RUNNER_TEMP ('BubuZip MSI Test ' + [Guid]::NewGuid().ToString('N'))
$exe = Join-Path $directory 'BubuZip.exe'
$shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'BubuZip/BubuZip.lnk'
if (Test-Path -LiteralPath $shortcut) { throw 'A BubuZip shortcut already exists.' }
$openWith = 'HKCU:\Software\Classes\.zip\OpenWithProgids'
$foreignValue = 'BubuZip.MsiTest.Foreign'
$foreignCreated = $false
try {
    Run-Msi "/i `"$msi`" INSTALLFOLDER=`"$directory`"" 'install'
    $arp = Get-Arp $product
    if ($arp.DisplayName -ne 'BubuZip' -or !$arp.UninstallString -or !(Test-Path -LiteralPath $shortcut)) {
        throw 'Missing app entry, uninstall command or Start menu shortcut.'
    }
    foreach ($file in Get-ChildItem -LiteralPath $publish -Recurse -File) {
        $relative = [IO.Path]::GetRelativePath($publish, $file.FullName)
        $installed = Join-Path $directory $relative
        if (!(Test-Path -LiteralPath $installed) -or
            (Get-FileHash -LiteralPath $installed).Hash -ne (Get-FileHash -LiteralPath $file.FullName).Hash) {
            throw "MSI payload mismatch: $relative"
        }
    }
    $preview = Join-Path $env:RUNNER_TEMP 'bubuzip-msi-preview.png'
    $app = Start-Process -FilePath $exe -ArgumentList "--shot `"$preview`"" -WindowStyle Hidden -PassThru -Wait
    if ($app.ExitCode -ne 0 -or !(Test-Path -LiteralPath $preview)) { throw 'Installed app did not render.' }
    # Repair must restore a removed payload file.
    Remove-Item -LiteralPath (Join-Path $directory 'BubuZip.Archive.ico')
    Run-Msi "/fa $product" 'repair'
    if (!(Test-Path -LiteralPath (Join-Path $directory 'BubuZip.Archive.ico'))) { throw 'Repair did not restore the archive icon.' }

    # Simulate registration through settings, without changing Windows protected defaults.
    $program = 'HKCU:\Software\Classes\BubuZip.Archive'
    $capabilities = 'HKCU:\Software\BubuZip\Capabilities'
    foreach ($key in @($program, $capabilities, $openWith, 'HKCU:\Software\RegisteredApplications')) {
        New-Item -Path $key -Force | Out-Null
    }
    New-ItemProperty -LiteralPath $program -Name BubuZipExecutable -Value $exe -PropertyType String -Force | Out-Null
    New-ItemProperty -LiteralPath $capabilities -Name BubuZipExecutable -Value $exe -PropertyType String -Force | Out-Null
    New-ItemProperty -LiteralPath $openWith -Name 'BubuZip.Archive' -Value '' -PropertyType String -Force | Out-Null
    New-ItemProperty -LiteralPath $openWith -Name $foreignValue -Value 'keep' -PropertyType String | Out-Null
    $foreignCreated = $true
    New-ItemProperty -LiteralPath 'HKCU:\Software\RegisteredApplications' -Name BubuZip -Value 'Software\BubuZip\Capabilities' -PropertyType String -Force | Out-Null
    # User-created files must survive upgrades and uninstall, even inside the installation directory.
    $userFile = Join-Path $directory 'keep-my-archive.zip'
    Set-Content -LiteralPath $userFile -Value 'user data'
    Run-Msi "/i `"$upgrade`"" 'upgrade'
    if ((Get-Arp $product) -or !(Get-Arp $nextProduct)) { throw 'Major upgrade did not replace the old product.' }
    if (!(Test-Path -LiteralPath $program) -or !(Test-Path -LiteralPath $exe)) { throw 'Upgrade lost integration or changed the install directory.' }
    Run-Msi "/x $nextProduct" 'uninstall'
    if (Get-Arp $nextProduct) { throw 'Uninstall left behind its app entry.' }
    foreach ($path in @($exe, $shortcut, $program, $capabilities)) {
        if (Test-Path -LiteralPath $path) { throw "Uninstall left behind: $path" }
    }
    $values = Get-ItemProperty -LiteralPath $openWith
    if ($values.PSObject.Properties.Name -contains 'BubuZip.Archive' -or $values.$foreignValue -ne 'keep') {
        throw 'Association cleanup removed another app or left its own entry.'
    }
    if ((Get-Content -LiteralPath $userFile) -ne 'user data') { throw 'Uninstall removed user data.' }
    Write-Host 'MSI install, payload hashes, rendering, repair, upgrade, uninstall and ownership checks passed.'
} finally {
    foreach ($code in @($nextProduct, $product)) {
        if ($installer.ProductState($code) -eq 5 -or (Get-Arp $code)) { Run-Msi "/x $code" 'cleanup' }
    }
    if ($foreignCreated) { Remove-ItemProperty -LiteralPath $openWith -Name $foreignValue -ErrorAction SilentlyContinue }
    [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)
}
