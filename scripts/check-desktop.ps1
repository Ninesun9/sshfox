$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$toolsRoot = Join-Path (Split-Path $projectRoot -Parent) '.tools'
$goPath = Join-Path $toolsRoot 'go\bin\go.exe'
if (-not (Test-Path -LiteralPath $goPath)) { $goPath = (Get-Command go -ErrorAction Stop).Source }
$env:GOPATH = Join-Path $toolsRoot 'gopath'
$env:GOCACHE = Join-Path $toolsRoot 'gocache'
$env:SSHFOX_DESKTOP_TEST = '1'
Set-Location -LiteralPath $projectRoot
& $goPath test -tags 'desktop,production,desktoptest' -run '^TestDesktopSmoke$' -count=1 -v -timeout 12m .
exit $LASTEXITCODE
