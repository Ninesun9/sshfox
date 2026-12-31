param([string]$Destination = "$env:LOCALAPPDATA\SSHFox\hosts.json")
$ErrorActionPreference = 'Stop'
$root = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'NetSarang Computer'
$seen = @{}
$nodes = @(foreach ($version in 8,7) {
    $dir = Join-Path $root "$version\Xshell\Sessions"
    if (!(Test-Path -LiteralPath $dir)) { continue }
    foreach ($file in Get-ChildItem -LiteralPath $dir -Filter *.xsh -Recurse -File) {
        $m = @{}
        foreach ($line in [IO.File]::ReadLines($file.FullName)) {
            if ($line -match '^(Host|Port|UserName|Protocol)=(.*)$') { $m[$Matches[1]] = $Matches[2].Trim() }
        }
        if ($m.Protocol -ne 'SSH' -or !$m.Host -or !$m.UserName -or [int]$m.Port -notin (1..65535)) { continue }
        $id = "$($m.UserName)@$($m.Host):$($m.Port)"
        if ($seen.ContainsKey($id)) { continue }
        $seen[$id] = $true
        [ordered]@{id=[guid]::NewGuid().ToString('N');name="$($file.BaseName) · X$version";address=$m.Host;port=[int]$m.Port;username=$m.UserName;authKind='password'}
    }
})
if (!$nodes.Count) { throw '未找到有效 SSH 会话' }
$json = ConvertTo-Json -InputObject @{version=1;hosts=$nodes} -Depth 5
[IO.Directory]::CreateDirectory((Split-Path $Destination)) | Out-Null
$stream = [IO.File]::Open($Destination,[IO.FileMode]::CreateNew)
try {
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    $stream.Write($bytes,0,$bytes.Length)
} finally { $stream.Dispose() }
"已创建 $($nodes.Count) 个主机配置"
