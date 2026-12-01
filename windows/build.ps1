$ErrorActionPreference = 'Stop'
Push-Location $PSScriptRoot
try {
    $output = Join-Path (Split-Path $PSScriptRoot) 'dist'
    New-Item -ItemType Directory -Force -Path $output | Out-Null
    $env:GOOS = 'windows'
    $env:GOARCH = 'amd64'
    $env:CGO_ENABLED = '0'
    $exe = Join-Path $output 'JianLu-Windows-x64.exe'
    go build -trimpath -ldflags '-s -w -H=windowsgui' -o $exe .
    if ($LASTEXITCODE -ne 0) { throw "Go build failed ($LASTEXITCODE)" }
    Write-Output $exe
} finally {
    Pop-Location
}
