[CmdletBinding()]
param([string]$ScriptPath = (Join-Path $PSScriptRoot '../installer/LocusPlanner.iss'))

$ErrorActionPreference = 'Stop'
if (!$env:LOCUS_WINDOWS_PUBLISHER -or !$env:LOCUS_VERSION) {
    throw 'Set LOCUS_WINDOWS_PUBLISHER and LOCUS_VERSION before compiling the installer.'
}
$temporaryRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$setup = Join-Path $temporaryRoot 'innosetup-6.7.4.exe'
Invoke-WebRequest 'https://github.com/jrsoftware/issrc/releases/download/is-6_7_4/innosetup-6.7.4.exe' -OutFile $setup
$signature = Get-AuthenticodeSignature -FilePath $setup
if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.GetNameInfo('SimpleName', $false) -ne 'Pyrsys B.V.') {
    throw 'Inno Setup publisher signature verification failed.'
}
$compilerDir = Join-Path $temporaryRoot ('locus-inno-' + [Guid]::NewGuid())
$install = Start-Process -FilePath $setup -WindowStyle Hidden -ArgumentList @('/CURRENTUSER', '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/NOICONS', "/DIR=`"$compilerDir`"") -Wait -PassThru
if ($install.ExitCode -ne 0) { throw 'Inno Setup installation failed.' }
try {
    & (Join-Path $compilerDir 'ISCC.exe') (Resolve-Path -LiteralPath $ScriptPath)
    if ($LASTEXITCODE -ne 0) { throw 'Inno Setup compilation failed.' }
} finally {
    $uninstall = Join-Path $compilerDir 'unins000.exe'
    if (Test-Path -LiteralPath $uninstall) {
        Start-Process -FilePath $uninstall -WindowStyle Hidden -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART') -Wait
    }
}
