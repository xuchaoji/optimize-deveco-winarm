#Requires -Version 7.0
<#
.SYNOPSIS
  把本仓库安装为 DSH 技能 optimize-deveco-winarm。

.DESCRIPTION
  复制 SKILL.md 与 scripts/ 到 DSH 的技能根目录（默认 %USERPROFILE%\.dsh\skills\optimize-deveco-winarm）。
  已存在时先备份为 .bak-<时间戳> 再覆盖。

.PARAMETER SkillsRoot
  DSH 技能根目录，默认 %USERPROFILE%\.dsh\skills

.EXAMPLE
  pwsh -File .\install.ps1

.EXAMPLE
  pwsh -File .\install.ps1 -SkillsRoot 'D:\dsh\skills'
#>
[CmdletBinding()]
param(
    [string]$SkillsRoot
)

$ErrorActionPreference = 'Stop'

if (-not $SkillsRoot) { $SkillsRoot = Join-Path $env:USERPROFILE '.dsh\skills' }

$repo = $PSScriptRoot
$target = Join-Path $SkillsRoot 'optimize-deveco-winarm'

if (-not (Test-Path (Join-Path $repo 'SKILL.md'))) {
    throw "当前目录不是本仓库（缺少 SKILL.md）：$repo"
}

New-Item -ItemType Directory -Force -Path $SkillsRoot | Out-Null

if (Test-Path $target) {
    $bak = "$target.bak-" + (Get-Date -Format 'yyyyMMddHHmmss')
    Move-Item $target $bak
    Write-Host "已备份旧技能：$bak"
}

New-Item -ItemType Directory -Force -Path (Join-Path $target 'scripts') | Out-Null
Copy-Item (Join-Path $repo 'SKILL.md') $target -Force
Copy-Item (Join-Path $repo 'scripts\*.ps1') (Join-Path $target 'scripts') -Force
if (Test-Path (Join-Path $repo 'README.md')) {
    Copy-Item (Join-Path $repo 'README.md') (Join-Path $target 'README.md') -Force
}

Write-Host "已安装到：$target"
Write-Host ''
Write-Host '自检（只读侦察）：'
Write-Host "  pwsh -File `"$target\scripts\deveco-arm64-optimize.ps1`" Recon"
Write-Host ''
Write-Host '重启 DSH 会话后，技能 optimize-deveco-winarm 会在目录中可见。'
