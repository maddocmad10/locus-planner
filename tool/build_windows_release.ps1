[CmdletBinding()]
param([switch]$SmokeOnly)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    $bundle = 'build/windows/x64/runner/Release'
    if (-not $SmokeOnly) {
        $email = $env:LOCUS_SUPPORT_EMAIL
        $privacy = $env:LOCUS_PRIVACY_URL
        if ($email -notmatch '^[^\s@]+@[^\s@]+\.[^\s@]+$' -or $email -match 'example\.invalid') {
            throw 'Set LOCUS_SUPPORT_EMAIL to the monitored support address.'
        }
        if ($privacy -notmatch '^https://[^/\s]+(?:/|$)' -or $privacy -match 'example\.invalid') {
            throw 'Set LOCUS_PRIVACY_URL to the published HTTPS policy.'
        }
        flutter pub get --enforce-lockfile
        if ($LASTEXITCODE) { throw 'Flutter dependency verification failed.' }
        dart run build_runner build --delete-conflicting-outputs
        if ($LASTEXITCODE) { throw 'Drift code generation failed.' }
        flutter build windows --release --no-pub --obfuscate --split-debug-info=build/symbols/windows `
            "--dart-define=LOCUS_SUPPORT_EMAIL=$email" "--dart-define=LOCUS_PRIVACY_URL=$privacy"
        if ($LASTEXITCODE) { throw 'Windows release build failed.' }
        dart tool/verify_release_bundle.dart --platform=windows "--path=$bundle" "--support-email=$email" "--privacy-url=$privacy"
    } else {
        dart tool/verify_release_bundle.dart --platform=windows "--path=$bundle"
    }
    if ($LASTEXITCODE) { throw 'Windows bundle verification failed.' }

    $profile = Join-Path ([IO.Path]::GetTempPath()) ("locus-release-" + [Guid]::NewGuid())
    New-Item -ItemType Directory -Path $profile | Out-Null
    $env:LOCALAPPDATA, $oldLocal = $profile, $env:LOCALAPPDATA
    $env:APPDATA, $oldRoaming = $profile, $env:APPDATA
    $env:LOCUS_SMOKE_READY_FILE, $oldReady = (Join-Path $profile 'planner.ready'), $env:LOCUS_SMOKE_READY_FILE
    try {
        $process = Start-Process -FilePath (Resolve-Path "$bundle/locus_planner.exe") -WindowStyle Hidden -PassThru
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(60)
            while (!(Test-Path -LiteralPath $env:LOCUS_SMOKE_READY_FILE)) {
                if ($process.HasExited) { throw "Planner exited with code $($process.ExitCode)." }
                if ([DateTime]::UtcNow -gt $deadline) { throw "Planner did not start. Smoke profile is $profile." }
                Start-Sleep -Milliseconds 250
            }
        } finally {
            if (!$process.HasExited) { Stop-Process -Id $process.Id }
        }
        dart tool/verify_release_bundle.dart "--database=$(Join-Path $profile 'locus_planner.db')"
        if ($LASTEXITCODE) { throw 'Fresh Windows release database verification failed.' }
    } finally {
        $env:LOCALAPPDATA = $oldLocal
        $env:APPDATA = $oldRoaming
        $env:LOCUS_SMOKE_READY_FILE = $oldReady
    }
} finally {
    Pop-Location
}
