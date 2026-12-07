# Copies the engine sources of the Mac app into Core\Engine (run before swift build).
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
if (Test-Path Core\Engine) { Remove-Item -Recurse -Force Core\Engine }
New-Item -ItemType Directory -Force Core\Engine | Out-Null
Get-Content core-files.txt | Where-Object { $_ -and -not $_.StartsWith("#") } | ForEach-Object {
    Copy-Item "..\Sources\$_" "Core\Engine\$_"
}
Write-Host "Engine: $((Get-ChildItem Core\Engine).Count) files"
