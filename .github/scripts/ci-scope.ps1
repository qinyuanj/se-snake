# .github/scripts/ci-scope.ps1 —— CI 四级变更范围路由脚本（pwsh 7，Ubuntu / Windows 通用）。
# 契约：非 PR、gh API/分页/Lua 分类故障写完整 T3 兜底退 0；I/O 或 GITHUB_OUTPUT 写入失败退非零。
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RouteTuples = @{
  T0  = @{ tier = "T0";  scope = "docs";   run_unit = "false"; native_mode = "docs-contract";    unit_shards = "[]";        unit_shard_count = "0" }
  T1  = @{ tier = "T1";  scope = "tools";  run_unit = "false"; native_mode = "native-with-slow"; unit_shards = "[]";        unit_shard_count = "0" }
  T2a = @{ tier = "T2a"; scope = "client"; run_unit = "true";  native_mode = "native-only";      unit_shards = "[1,2]";     unit_shard_count = "2" }
  T2b = @{ tier = "T2b"; scope = "gate";   run_unit = "true";  native_mode = "native-only";      unit_shards = "[1,2]";     unit_shard_count = "2" }
  T2c = @{ tier = "T2c"; scope = "arena";  run_unit = "true";  native_mode = "native-only";      unit_shards = "[1,2,3]";   unit_shard_count = "3" }
  T3  = @{ tier = "T3";  scope = "full";   run_unit = "true";  native_mode = "native-with-slow"; unit_shards = "[1,2,3,4]"; unit_shard_count = "4" }
}
$ExpectedKeys = @("tier", "scope", "run_unit", "native_mode", "unit_shards", "unit_shard_count", "reason")

function New-T3Text {
  param([string]$Reason)
  $cleanReason = ($Reason -replace "[\r\n\x00-\x1f\x7f]", " ")
  if ([string]::IsNullOrWhiteSpace($cleanReason)) { $cleanReason = "Fail-Closed 兜底 T3 全量" }
  $t = $RouteTuples.T3
  return ("tier=" + $t.tier + "`n" + "scope=" + $t.scope + "`n" + "run_unit=" + $t.run_unit + "`n" +
    "native_mode=" + $t.native_mode + "`n" + "unit_shards=" + $t.unit_shards + "`n" +
    "unit_shard_count=" + $t.unit_shard_count + "`nreason=" + $cleanReason + "`n")
}

function Assert-ValidRouteText {
  param([string]$Text, [string]$Label)
  if ([string]::IsNullOrWhiteSpace($Text)) { throw "$Label 输出为空（禁止输出为空仍成功）" }
  $map = @{}
  $norm = $Text -replace "`r`n", "`n"
  if (-not $norm.EndsWith("`n")) { throw "$Label 输出末行缺少换行" }
  $lines = $norm.Substring(0, $norm.Length - 1) -split "`n"
  if ($lines.Count -ne $ExpectedKeys.Count) { throw "$Label 输出行数不为 7: $($lines.Count)" }
  foreach ($line in $lines) {
    $idx = $line.IndexOf("=")
    if ($idx -lt 1) { throw "$Label 非法输出行: $line" }
    $k = $line.Substring(0, $idx)
    $v = $line.Substring($idx + 1)
    if ($ExpectedKeys -cnotcontains $k) { throw "$Label 未知输出键: $k" }
    if ($map.ContainsKey($k)) { throw "$Label 重复输出键: $k" }
    if ($v.Length -eq 0 -or ($v -match "[\x00-\x1f\x7f]")) { throw "$Label 输出值非法或含控制字符: $k" }
    $map[$k] = $v
  }
  if (-not $RouteTuples.ContainsKey($map["tier"])) { throw "非法 tier 输出" }
  $t = $RouteTuples[$map["tier"]]
  if ($map["tier"] -cne $t.tier) { throw "tier 大小写非法" }
  foreach ($field in @("scope", "run_unit", "native_mode", "unit_shards", "unit_shard_count")) {
    if ($map[$field] -cne $t[$field]) { throw "tier 与 $field 输出不一致" }
  }
  return $true
}

function Invoke-External {
  param([string]$Exe, [string[]]$CmdArgs, [string]$WorkDir, [string]$Tag)
  $outFile = Join-Path $WorkDir "$Tag.stdout"
  $errFile = Join-Path $WorkDir "$Tag.stderr"
  $prevNative = $null
  if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Global -ErrorAction SilentlyContinue) {
    $prevNative = $global:PSNativeCommandUseErrorActionPreference
    $global:PSNativeCommandUseErrorActionPreference = $false
  }
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  try {
    & $Exe @CmdArgs > $outFile 2> $errFile
    $code = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $prevEap
    if ($null -ne $prevNative) { $global:PSNativeCommandUseErrorActionPreference = $prevNative }
  }
  $outText = if (Test-Path -LiteralPath $outFile) { [System.IO.File]::ReadAllText($outFile) } else { "" }
  $errText = if (Test-Path -LiteralPath $errFile) { [System.IO.File]::ReadAllText($errFile) } else { "" }
  return @{ code = $code; stdout = $outText; stderr = $errText }
}

function Find-Lua54 {
  foreach ($cand in @("lua5.4", "lua")) {
    $cmd = Get-Command $cand -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $cmd) { continue }
    try {
      $checkArgs = @("-e", "os.exit(_VERSION == [==[Lua 5.4]==] and 0 or 1)")
      $check = Invoke-External -Exe $cmd.Source -CmdArgs $checkArgs -WorkDir $script:WorkDir -Tag "lua-check"
      if ($check.code -eq 0) { return $cmd.Source }
    } catch {
      continue
    }
  }
  return $null
}

function Resolve-ScopeRouting {
  $eventName = $env:EVENT_NAME
  if ([string]::IsNullOrEmpty($eventName)) { $eventName = "unknown" }
  $repo = $env:REPOSITORY
  if ([string]::IsNullOrEmpty($repo)) { $repo = $env:GITHUB_REPOSITORY }
  $prNumber = $env:PR_NUMBER

  if ($eventName -cne "pull_request") {
    return New-T3Text "非 PR 事件（$eventName），执行 T3 全量矩阵"
  }
  if ([string]::IsNullOrWhiteSpace($prNumber) -or $prNumber -notmatch "^\d+$" -or [string]::IsNullOrWhiteSpace($repo)) {
    return New-T3Text "缺少合法的 PR 编号或仓库名（Fail-Closed 兜底 T3）"
  }
  $luaBin = Find-Lua54
  if ($null -eq $luaBin) {
    return New-T3Text "Lua 5.4 不可用，Fail-Closed 兜底 T3 全量"
  }

  $metaRes = Invoke-External -Exe "gh" -CmdArgs @("api", "repos/$repo/pulls/$prNumber") -WorkDir $script:WorkDir -Tag "pr-meta"
  if ($metaRes.code -ne 0) {
    return New-T3Text "PR 元数据 API 失败（exit=$($metaRes.code)），Fail-Closed 兜底 T3 全量"
  }
  $changedFiles = 0L
  try {
    $metaObj = $metaRes.stdout | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $metaObj -or $null -eq $metaObj.changed_files -or $metaObj.changed_files -isnot [ValueType]) {
      return New-T3Text "PR 元数据缺少整数 changed_files 字段，Fail-Closed 兜底 T3 全量"
    }
    $changedFiles = [long]$metaObj.changed_files
  } catch {
    return New-T3Text "PR 元数据 JSON 解析失败，Fail-Closed 兜底 T3 全量"
  }
  if ($changedFiles -le 0) {
    return New-T3Text "PR changed_files 非正数，Fail-Closed 兜底 T3 全量"
  }
  if ($changedFiles -gt 3000) {
    return New-T3Text "PR changed_files=$changedFiles 超过 GitHub 文件分页 3000 上限，Fail-Closed 兜底 T3 全量"
  }

  $filesRes = Invoke-External -Exe "gh" -CmdArgs @("api", "--paginate", "--slurp", "repos/$repo/pulls/$prNumber/files?per_page=100") -WorkDir $script:WorkDir -Tag "pr-files"
  if ($filesRes.code -ne 0) {
    return New-T3Text "PR 文件列表 API 失败（exit=$($filesRes.code)），Fail-Closed 兜底 T3 全量"
  }
  $pages = $null
  try {
    $pages = @($filesRes.stdout | ConvertFrom-Json -ErrorAction Stop)
  } catch {
    return New-T3Text "PR 文件分页 JSON 解析失败，Fail-Closed 兜底 T3 全量"
  }
  if ($pages.Count -eq 0) {
    return New-T3Text "PR 文件分页外层数组为空或结构异常，Fail-Closed 兜底 T3 全量"
  }
  $items = New-Object "System.Collections.Generic.List[object]"
  foreach ($page in $pages) {
    if ($null -eq $page -or $page -is [string] -or -not ($page -is [System.Collections.IEnumerable])) {
      return New-T3Text "PR 文件分页包含非数组页，Fail-Closed 兜底 T3 全量"
    }
    foreach ($item in $page) { $items.Add($item) }
  }
  if ($items.Count -ne $changedFiles -or $items.Count -gt 3000) {
    return New-T3Text "PR 文件分页条数 $($items.Count) 与 changed_files 不一致或超 3000，Fail-Closed 兜底 T3 全量"
  }

  $paths = New-Object "System.Collections.Generic.List[string]"
  $seenNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
  $seenPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
  foreach ($item in $items) {
    if ($null -eq $item -or $null -eq $item.PSObject.Properties["filename"] -or $item.filename -isnot [string] -or [string]::IsNullOrEmpty($item.filename)) {
      return New-T3Text "PR 文件条目缺少有效 filename 字段，Fail-Closed 兜底 T3 全量"
    }
    if (-not $seenNames.Add($item.filename)) {
      return New-T3Text "PR 文件分页存在重复 filename（疑似分页损坏），Fail-Closed 兜底 T3 全量"
    }
    if ($item.PSObject.Properties["status"] -and $item.status -eq "renamed") {
      if (-not $item.PSObject.Properties["previous_filename"] -or $item.previous_filename -isnot [string] -or [string]::IsNullOrEmpty($item.previous_filename)) {
        return New-T3Text "renamed 条目缺少 previous_filename，Fail-Closed 兜底 T3 全量"
      }
    }
    $candidates = @($item.filename)
    if ($item.PSObject.Properties["previous_filename"] -and $item.previous_filename -is [string] -and -not [string]::IsNullOrEmpty($item.previous_filename)) {
      $candidates += $item.previous_filename
    }
    foreach ($p in $candidates) {
      if ($p -match "[\x00-\x1f\x7f]") {
        return New-T3Text "文件路径含控制字符或换行（名单奇异损坏），Fail-Closed 兜底 T3 全量"
      }
      if ($seenPaths.Add($p)) { $paths.Add($p) }
    }
  }

  $nulFile = Join-Path $script:WorkDir "changed-files.nul"
  $candOut = Join-Path $script:WorkDir "candidate.out"
  [System.IO.File]::WriteAllText($nulFile, ($paths -join [string][char]0), [System.Text.UTF8Encoding]::new($false))
  $scopeScript = Join-Path $script:RepoRoot "tools/ci_scope.lua"
  $luaRes = Invoke-External -Exe $luaBin -CmdArgs @($scopeScript, "--event", "pull_request", "--files-nul", $nulFile, "--root", $script:RepoRoot, "--github-output", $candOut) -WorkDir $script:WorkDir -Tag "lua-classify"
  if ($luaRes.code -ne 0 -or -not (Test-Path -LiteralPath $candOut)) {
    return New-T3Text "范围分类脚本执行异常（exit=$($luaRes.code)），Fail-Closed 兜底 T3 全量"
  }
  $candidateText = [System.IO.File]::ReadAllText($candOut)
  try {
    Assert-ValidRouteText -Text $candidateText -Label "Lua 分类候选" | Out-Null
    return $candidateText
  } catch {
    return New-T3Text "范围分类脚本输出自检失败，Fail-Closed 兜底 T3 全量"
  }
}

$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot ".." "..")).ProviderPath
$ghOut = $env:GITHUB_OUTPUT
$exitCode = 0
try {
  if ([string]::IsNullOrWhiteSpace($ghOut)) { throw "GITHUB_OUTPUT 环境变量为空或缺失" }
  $ghParent = Split-Path -Parent $ghOut
  if ([string]::IsNullOrWhiteSpace($ghParent) -or -not (Test-Path -LiteralPath $ghParent -PathType Container)) {
    throw "GITHUB_OUTPUT 所在目录不存在"
  }
  if (Test-Path -LiteralPath $ghOut -PathType Container) { throw "GITHUB_OUTPUT 指向了目录而非文件" }

  $tmpBase = $env:RUNNER_TEMP
  if ([string]::IsNullOrWhiteSpace($tmpBase)) { $tmpBase = [System.IO.Path]::GetTempPath() }
  $script:WorkDir = Join-Path $tmpBase ("ci-scope-" + [guid]::NewGuid().ToString("N"))
  New-Item -ItemType Directory -Path $script:WorkDir -ErrorAction Stop | Out-Null
  try {
    $finalText = Resolve-ScopeRouting
    Assert-ValidRouteText -Text $finalText -Label "最终路由输出" | Out-Null
    [System.IO.File]::AppendAllText($ghOut, $finalText, [System.Text.UTF8Encoding]::new($false))
    Write-Output $finalText
  } finally {
    Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
  }
} catch {
  [Console]::Error.WriteLine("ci-scope 内部错误（让 scope Job 非零失败，交由 gate 拦截）: " + $_.Exception.Message)
  $exitCode = 1
}
exit $exitCode
