# Makes the permanent key that signs the phone app, and helps to store it in
# GitHub. Run it once on a Windows PC: paste this whole file into PowerShell.
# Running it again shows the same key again; it never replaces a key.
& {
  $ErrorActionPreference = 'Stop'
  $page = 'https://github.com/HexasSS/localflies/settings/secrets/actions/new'
  $folder = Join-Path $HOME 'localflies-signing-key'
  $keyFile = Join-Path $folder 'localflies.p12'
  $passwordFile = Join-Path $folder 'password.txt'
  if (-not (Test-Path $keyFile)) {
    New-Item -ItemType Directory -Force $folder | Out-Null
    $bytes = New-Object byte[] 24
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    $random.GetBytes($bytes)
    $password = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    Set-Content -Path $passwordFile -Value $password -Encoding Ascii
    $certificate = New-SelfSignedCertificate -Type Custom -Subject 'CN=localflies' `
      -KeyAlgorithm RSA -KeyLength 4096 -HashAlgorithm SHA256 `
      -KeyExportPolicy Exportable -NotAfter (Get-Date).AddYears(50) `
      -CertStoreLocation 'Cert:\CurrentUser\My'
    try {
      $secure = ConvertTo-SecureString $password -AsPlainText -Force
      Export-PfxCertificate -Cert $certificate -FilePath $keyFile -Password $secure | Out-Null
    } finally {
      Remove-Item "Cert:\CurrentUser\My\$($certificate.Thumbprint)" -DeleteKey
    }
  }
  $secrets = @(
    @('ANDROID_KEYSTORE_BASE64', [Convert]::ToBase64String([IO.File]::ReadAllBytes($keyFile))),
    @('ANDROID_KEYSTORE_PASSWORD', (Get-Content $passwordFile -Raw).Trim())
  )
  $number = 0
  foreach ($secret in $secrets) {
    $number++
    Write-Host "`nSecret $number of 2: $($secret[0])" -ForegroundColor Cyan
    Set-Clipboard -Value $secret[0]
    Start-Process $page
    Write-Host 'A GitHub page opened. Click the Name box and press Ctrl+V.'
    Read-Host 'Then come back here and press Enter' | Out-Null
    Set-Clipboard -Value $secret[1]
    Write-Host 'Now click the Secret box, press Ctrl+V, and click Add secret.'
    Read-Host 'Then come back here and press Enter' | Out-Null
  }
  Set-Clipboard -Value ' '
  Write-Host "`nDone. Keep a private copy of this folder, for example on a USB drive:" -ForegroundColor Green
  Write-Host $folder
}
