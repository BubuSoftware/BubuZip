#Requires -Version 7.0
param(
    [string]$PublishDirectory,
    [string]$Version,
    [string]$OutputPath,
    [string]$CertificateThumbprint
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
if (!$PublishDirectory) { $PublishDirectory = Join-Path $root 'out/windows-x64' }
$publish = (Resolve-Path -LiteralPath $PublishDirectory).ProviderPath
if (!$Version) { $Version = ([xml](Get-Content -Raw (Join-Path $root 'Directory.Build.props'))).Project.PropertyGroup.Version }
if ($Version -notmatch '^(\d+)\.(\d+)\.(\d+)(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?$') { throw 'Invalid release version.' }
$parts = @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
if ($parts[0] -gt 255 -or $parts[1] -gt 255 -or $parts[2] -gt 65535) { throw 'MSI version limits: major/minor <= 255, patch <= 65535.' }
$msiVersion = $parts -join '.'
if (!$OutputPath) { $OutputPath = Join-Path $root "dist/BubuZip-$Version-windows-x64.msi" }
$output = [IO.Path]::GetFullPath($OutputPath)
if ([IO.Path]::GetExtension($output) -ne '.msi') { throw 'OutputPath must end in .msi.' }
& (Join-Path $PSScriptRoot 'verify-windows-nativeaot.ps1') -OutputDirectory $publish -Architecture x64
foreach ($file in @('BubuZip.exe', 'BubuZip.Archive.ico', 'BubuZipShell.dll', 'BubuZip.ContextMenu.msix',
                    'resources.pri', 'libHarfBuzzSharp.dll', 'vello_ffi.dll', 'vello_sparse_ffi.dll',
                    'Assets/Square44x44Logo.targetsize-32_altform-unplated.png',
                    'Assets/Square44x44Logo.targetsize-32_altform-lightunplated.png')) {
    if (!(Test-Path -LiteralPath (Join-Path $publish $file) -PathType Leaf)) { throw "Missing MSI payload: $file" }
}
if ($CertificateThumbprint) {
    & (Join-Path $PSScriptRoot 'verify-windows-signature.ps1') -CertificateThumbprint $CertificateThumbprint `
        -Path @((Join-Path $publish 'BubuZip.exe'), (Join-Path $publish 'BubuZipShell.dll'), (Join-Path $publish 'BubuZip.ContextMenu.msix'))
    foreach ($file in @('BubuZip.Signing.cer', 'Windows-Certificate.txt', 'Windows-Certificate-Fingerprint.txt')) {
        if (!(Test-Path -LiteralPath (Join-Path $publish $file))) { throw "Missing signing documentation: $file" }
    }
}
$build = Join-Path $root ('out/msi-build-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $build, (Split-Path $output -Parent) | Out-Null
Push-Location $root
try {
    & dotnet tool restore
    if ($LASTEXITCODE) { throw 'WiX tool restore failed.' }
    & dotnet tool run wix extension add -g WixToolset.UI.wixext/4.0.6
    if ($LASTEXITCODE) { throw 'WiX UI extension restore failed.' }
    & python (Join-Path $PSScriptRoot 'windows-installer/harvest.py') $publish (Join-Path $build 'Payload.wxs')
    if ($LASTEXITCODE) { throw 'MSI payload generation failed.' }
    & dotnet tool run wix build (Join-Path $PSScriptRoot 'windows-installer/Package.wxs') (Join-Path $build 'Payload.wxs') `
        -arch x64 -culture zh-CN -ext WixToolset.UI.wixext -intermediateFolder $build `
        -d "MsiVersion=$msiVersion" -d "DisplayVersion=$Version" -d "AppIcon=$(Join-Path $root 'assets/icons/BubuZip.ico')" `
        -o (Join-Path $build 'BubuZip.msi')
    if ($LASTEXITCODE) { throw 'MSI build/validation failed.' }
    $msi = Join-Path $build 'BubuZip.msi'
    if ($CertificateThumbprint) {
        $sdkRoot = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits/10/bin'
        $sdk = Get-ChildItem $sdkRoot -Directory | Where-Object { $_.Name -match '^10\.0\.' -and
            (Test-Path (Join-Path $_.FullName 'x64/signtool.exe')) } | Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
        if (!$sdk) { throw 'Windows SDK signtool.exe is required.' }
        & (Join-Path $sdk.FullName 'x64/signtool.exe') sign /fd SHA256 /sha1 $CertificateThumbprint /tr http://timestamp.digicert.com /td SHA256 $msi
        if ($LASTEXITCODE) { throw 'MSI signing failed.' }
        & (Join-Path $PSScriptRoot 'verify-windows-signature.ps1') -Path $msi -CertificateThumbprint $CertificateThumbprint
    }
    Copy-Item -LiteralPath $msi -Destination $output -Force
    Write-Host "Packaged Windows x64 MSI: $output"
} finally { Pop-Location }
