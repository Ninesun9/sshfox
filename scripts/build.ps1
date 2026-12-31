param([switch]$Dev)
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$oldLocation = Get-Location
$oldPath = $env:PATH
$oldGoPath = $env:GOPATH
$oldGoCache = $env:GOCACHE
try {
    Set-Location -LiteralPath $projectRoot
    $goCommand = Get-Command go -ErrorAction SilentlyContinue
    $workspaceTools = Join-Path (Split-Path $projectRoot -Parent) '.tools'
    if (-not $goCommand) {
        $portableGo = Join-Path $workspaceTools 'go\bin\go.exe'
        if (-not (Test-Path -LiteralPath $portableGo)) { throw '请先安装 Go 1.26 或更新版本。' }
        $env:PATH = (Split-Path $portableGo -Parent) + ';' + $env:PATH
    }
    if (Test-Path -LiteralPath (Join-Path $workspaceTools 'gopath')) {
        $env:GOPATH = Join-Path $workspaceTools 'gopath'
        $env:GOCACHE = Join-Path $workspaceTools 'gocache'
    }
    New-Item -ItemType Directory -Path 'build' -Force | Out-Null
    New-Item -ItemType Directory -Path 'frontend\dist' -Force | Out-Null
    New-Item -ItemType File -Path 'frontend\dist\.gitkeep' -Force | Out-Null
    # Wails only generates the native icon when the cached ICO is absent.
    if (Test-Path -LiteralPath 'build\windows\icon.ico') {
        Remove-Item -LiteralPath 'build\windows\icon.ico' -Force
    }
    Copy-Item -LiteralPath 'resources\appicon.png' -Destination 'build\appicon.png' -Force
    if ($Dev) {
        & go run github.com/wailsapp/wails/v2/cmd/wails@v2.17.4 dev
    } else {
        & go run github.com/wailsapp/wails/v2/cmd/wails@v2.17.4 build -platform windows/amd64 -webview2 error
    }
    if ($LASTEXITCODE -ne 0) { throw "Wails 构建失败，退出码 $LASTEXITCODE" }
} finally {
    if (Test-Path -LiteralPath (Join-Path $projectRoot 'frontend\dist')) {
        New-Item -ItemType File -Path (Join-Path $projectRoot 'frontend\dist\.gitkeep') -Force | Out-Null
    }
    Set-Location -LiteralPath $oldLocation
    $env:PATH = $oldPath
    $env:GOPATH = $oldGoPath
    $env:GOCACHE = $oldGoCache
}
