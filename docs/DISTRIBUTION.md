# Distribution, signing and updates

## Windows installer

The tagged Windows release workflow builds:

- a ZIP of `build/windows/x64/runner/Release`;
- an Inno Setup installer from `installer/LocusPlanner.iss`;
- SHA-256 checksums for both.

The tagged Windows release workflow requires signing credentials for both the
inner executable and the Inno Setup installer. Each signature is timestamped
and verified with `signtool verify /pa` before artifacts are uploaded.
Tags of the form `v1.6.2-rc1` create a draft prerelease. Keep acceptance
evidence in a restricted location and review the draft before promotion.

The selected Windows route is an **OV code-signing certificate** with the
direct-download installer. The canonical Windows release script verifies
encryption on a fresh profile and builds with obfuscation.
symbols are archived separately. The executable's version resource identifies
**Locus Planner** as the company and product. The installer requires
`LOCUS_VERSION` and fails rather than falling back to an old version; the
release workflow derives it from `pubspec.yaml`.

The repository `LICENSE` is now a proprietary EULA. The legal entity named in
the EULA, installer publisher and certificate subject still needs to be filled
in before a public release.

Android release builds fail without a real signing key by default. Use
`-Plocus.allowDebugSigned=true` (or `LOCUS_ALLOW_DEBUG_SIGNING=true`) only for
throwaway local/CI build checks; those APKs are debug-signed and must not be
distributed.

### Signing in CI

Add these protected repository secrets (the private key never enters the
repository):

- `WINDOWS_CERTIFICATE_BASE64`: the `.pfx`, encoded with
  `[Convert]::ToBase64String([IO.File]::ReadAllBytes('cert.pfx'))`
- `WINDOWS_CERTIFICATE_PASSWORD`
- `WINDOWS_CERTIFICATE_SUBJECT`

Set the repository variable `LOCUS_WINDOWS_PUBLISHER` to the verified
installer publisher. Set `LOCUS_SUPPORT_EMAIL` and `LOCUS_PRIVACY_URL`
to the real support address and published privacy policy in release secrets.

The workflow uses the Windows SDK `signtool` with SHA-256 and the DigiCert
timestamp service. It runs only for `v*.*.*` tags. The expected result is no
"unknown publisher" warning for EV certificates; OV reputation accumulates with
downloads.

### Signing options

| Option | Effect | Use when |
| --- | --- | --- |
| Self-signed certificate | Removes the "unknown publisher" text only after each user installs the certificate into Trusted Publishers. Still not trusted by default. | Internal testing or a small group that can follow instructions. |
| OV code-signing certificate | SmartScreen reputation accumulates with downloads; hardware token or cloud HSM is normally required. | Public releases. |
| EV code-signing certificate | Immediate SmartScreen reputation in most cases; higher cost and stricter identity checks. | Public releases where first-run trust matters. |

Sign both the installer and the inner executable, and timestamp the signature so
it stays valid after the certificate expires. A typical `signtool` invocation
with a certificate in the Windows certificate store is:

```powershell
signtool sign /a /fd SHA256 /tr http://timestamp.digicert.com /td SHA256 `
  dist\LocusPlanner-Setup.exe
```

Keep the certificate private key out of the repository and CI logs. If signing is
added to CI, store the certificate and password as protected secrets and sign
only tagged release artifacts.

## Updates

There is **no automatic updater** yet. The supported update path is:

1. Download the newer installer (or ZIP) and its SHA-256 checksum.
2. Verify the checksum.
3. Run the installer over the existing installation.
4. The SQLite database in the application-support folder, settings and backups
   are kept; the installer does not remove user data.

`package_info_plus` exposes the running version, which is shown in the app's
about/settings area. A manual "check for updates" would compare that with the
latest release tag; a future automatic updater should verify a signed manifest
and the installer signature before running it.

## Android APK

Release signing is configured in `android/key.properties` or with the
`LOCUS_KEYSTORE_FILE`, `LOCUS_KEYSTORE_PASSWORD`, `LOCUS_KEY_ALIAS` and
`LOCUS_KEY_PASSWORD` environment variables. Release builds fail without them
unless the debug-signing opt-in is passed. See
[ANDROID_RELEASE.md](ANDROID_RELEASE.md) for the full procedure.

Never commit a keystore or `key.properties`. Distributing the APK directly means
users install updates themselves; the database survives an in-place update
because the application ID does not change. Switching application ID later makes
Android treat the app as a different installation with separate data.

## What goes into a shared archive

Create source archives with `git archive` (or GitHub's "Download source"), not by
ZIPping the working folder. `.gitattributes` marks `android/local.properties`,
`android/build/`, `build/` and similar paths as `export-ignore`, so SDK paths,
Gradle reports and compiled output are not handed out. Release binaries belong in
the release assets, not in the source archive.
