#Requires -Version 5.1
<#
.SYNOPSIS
    心动模式真机回归：升级安装 → 首启迁移日志 → 强杀窗口 → 诊断快照。

.DESCRIPTION
    把手工验证固化成脚本（详见 docs/心动模式与画像-重构方案.md §8）：
      1. hdc 覆盖安装签名 HAP，抓 ProfileService/ProfileStore 启动日志；
      2. 在 1.4–2.0 秒的写窗口内反复强杀，校验画像文件始终是完整 JSON；
      3. 调用「写入心动诊断日志」等价的 hilog 检查（HeartDiag 12 行）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools/device-heart-verify.ps1 -Hap entry/build/default/outputs/default/entry-default-signed.hap
#>
param(
  [Parameter(Mandatory = $true)][string]$Hap,
  [string]$Bundle = 'com.example.listen',
  [string]$Hdc = 'D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe',
  [int]$KillRounds = 4
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path $Hap)) { throw "HAP 不存在: $Hap" }
if (-not (Test-Path $Hdc)) { throw "hdc 不存在: $Hdc" }

function Invoke-Hdc([string[]]$HdcArgs) { & $Hdc @HdcArgs }
function Get-FilesDir { "/data/app/el2/100/base/$Bundle/haps/entry/files" }

Write-Host "== 1) 覆盖安装 =="
Invoke-Hdc @('shell', "aa force-stop $Bundle") | Out-Null
Invoke-Hdc @('install', '-r', (Resolve-Path $Hap).Path) | Select-Object -Last 2
Start-Sleep -Milliseconds 700

Write-Host "== 2) 启动并抓迁移日志 =="
Invoke-Hdc @('shell', 'hilog', '-r') | Out-Null
Invoke-Hdc @('shell', "aa start -a EntryAbility -b $Bundle") | Out-Null
Start-Sleep -Seconds 5
$init = Invoke-Hdc @('shell', "hilog -x | grep -E 'Profile(Store|Service)' | tail -3")
$init | Write-Host
if (-not ($init -match 'ProfileService: init')) { throw '首启没看到 ProfileService init（可能被锁屏挡住，先解锁再重试）' }

Write-Host "== 3) 强杀窗口（写一半不能坏文件）=="
$files = Get-FilesDir
$tmp = Join-Path $env:TEMP 'heart-verify'
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
for ($i = 0; $i -lt $KillRounds; $i++) {
  $delay = 1400 + ($i * 150)
  Invoke-Hdc @('shell', "aa start -a EntryAbility -b $Bundle") | Out-Null
  Start-Sleep -Milliseconds $delay
  Invoke-Hdc @('shell', "aa force-stop $Bundle") | Out-Null
  Invoke-Hdc @('file', 'recv', "$files/heart_profile.json", "$tmp/p$i.json") | Out-Null
  $ok = $false
  try { Get-Content "$tmp/p$i.json" -Raw | ConvertFrom-Json | Out-Null; $ok = $true } catch { }
  Write-Host ("  强杀@{0}ms → {1}" -f $delay, ($(if ($ok) { 'JSON 完整' } else { '损坏' })))
  if (-not $ok) { throw "第 $i 轮强杀后画像文件损坏" }
}
$leftover = Invoke-Hdc @('shell', "ls $files/heart_profile.json.tmp 2>/dev/null")
if ($leftover) { throw "残留 tmp 文件: $leftover" }

Write-Host "== 4) 诊断快照 =="
$diag = Invoke-Hdc @('shell', "hilog -x | grep 'HeartDiag' | tail -14")
if (-not $diag) {
  Write-Host '  没抓到 HeartDiag（需在设置页点一次「写入心动诊断日志」）'
} else {
  $diag | Write-Host
}

Write-Host "== 完成：迁移/强杀/诊断检查结束 =="

