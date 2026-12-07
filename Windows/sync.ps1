# Copies the engine sources of the Mac app into Core\Engine (run before swift build). Each copy gets
# `import NebulistPortable` in front of its first line (a comment), so line numbers stay the same.
$ErrorActionPreference = "Stop"
$engine = Join-Path $PSScriptRoot "Core\Engine"
if (Test-Path $engine) { Remove-Item -Recurse -Force $engine }
New-Item -ItemType Directory -Force $engine | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)
Get-Content (Join-Path $PSScriptRoot "core-files.txt") | Where-Object { $_ -and -not $_.StartsWith("#") } | ForEach-Object {
    $text = [IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\Sources\$_"), $utf8)
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot "Core\Engine\$_"), "import NebulistPortable " + $text, $utf8)
}
Write-Host "Engine: $((Get-ChildItem $engine).Count) files"
