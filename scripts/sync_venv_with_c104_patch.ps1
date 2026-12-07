<#
.SYNOPSIS
    同步 Python 依赖，同时保住本地编译的 c104 补丁 wheel。

.DESCRIPTION
    本项目依赖 c104 的一个本地补丁（新增 c104.CommandStage，用于 IEC104
    遥控「预置 / 执行」三态）。但 pyproject.toml 的 [tool.uv.sources] 把 c104
    指向了 600888/iec104-python 的 git 提交，因此直接跑 `uv sync` 会用上游
    版本覆盖掉打了补丁的 wheel，三态能力静默退化为 auto（只告警、不崩溃），
    排查起来非常痛苦。

    注意：uv 的 `--no-install-package c104` 不能用于本场景 —— 它会把 c104
    从环境里「卸载」而非保留已装版本，结果更糟。

    本脚本的做法是：
      1. 跑 `uv sync`（照常同步其它依赖）；
      2. 用本地 wheel 强制重装 c104，覆盖回去；
      3. 校验 c104.CommandStage 是否存在，不存在则非零退出。

.PARAMETER WheelPath
    本地编译的 c104 wheel 路径。默认 F:\GITHUBCODE\c104-src\dist\ 下
    最新的 c104-*.whl。

.PARAMETER SkipSync
    只做 c104 重装与校验，不跑 uv sync（例如刚 sync 过，只想修 c104）。

.EXAMPLE
    pwsh -File scripts/sync_venv_with_c104_patch.ps1

.EXAMPLE
    pwsh -File scripts/sync_venv_with_c104_patch.ps1 -SkipSync
#>
[CmdletBinding()]
param(
    [string]$WheelPath,
    [switch]$SkipSync
)

$ErrorActionPreference = 'Stop'

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$VenvPython = Join-Path $ProjectRoot '.venv\Scripts\python.exe'
$C104DistDir = 'F:\GITHUBCODE\c104-src\dist'

function Write-Step($Message) {
    Write-Host "==> $Message" -ForegroundColor Cyan
}

# ---------------------------------------------------------------- 定位 wheel
if (-not $WheelPath) {
    if (-not (Test-Path $C104DistDir)) {
        throw "找不到 c104 源码构建目录: $C104DistDir；请用 -WheelPath 指定 wheel。"
    }
    $candidate = Get-ChildItem -Path $C104DistDir -Filter 'c104-*.whl' |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if (-not $candidate) {
        throw "$C104DistDir 下没有 c104-*.whl，请先编译补丁 wheel。"
    }
    $WheelPath = $candidate.FullName
}

if (-not (Test-Path $WheelPath)) {
    throw "wheel 不存在: $WheelPath"
}
if (-not (Test-Path $VenvPython)) {
    throw "找不到虚拟环境解释器: $VenvPython"
}

Write-Step "使用补丁 wheel: $WheelPath"

# -------------------------------------------------------------- 检查补丁状态
function Test-CommandStage {
    $code = 'import c104, sys; sys.exit(0 if hasattr(c104, "CommandStage") else 1)'
    & $VenvPython -c $code 2>$null
    return ($LASTEXITCODE -eq 0)
}

$hadPatch = Test-CommandStage

# ---------------------------------------------------------------- 同步依赖
if (-not $SkipSync) {
    Write-Step '同步依赖 (uv sync)…'
    # 本机环境变量代理对 GitHub 不通，走 .git/config 里的代理配置
    $env:HTTPS_PROXY = $null
    $env:HTTP_PROXY = $null
    Push-Location $ProjectRoot
    try {
        & uv sync --extra dev --extra build
        if ($LASTEXITCODE -ne 0) {
            throw "uv sync 失败 (exit $LASTEXITCODE)"
        }
    }
    finally {
        Pop-Location
    }
}

# --------------------------------------------------------- 重装 c104 补丁
Write-Step '用本地 wheel 覆盖 c104…'
$env:UV_LINK_MODE = 'copy'
& uv pip install --python $VenvPython --no-deps --force-reinstall $WheelPath
if ($LASTEXITCODE -ne 0) {
    throw "c104 wheel 安装失败 (exit $LASTEXITCODE)"
}

# ------------------------------------------------------------------- 校验
Write-Step '校验 c104.CommandStage…'
if (-not (Test-CommandStage)) {
    throw 'c104.CommandStage 不存在 —— 补丁未生效，IEC104 三态遥控会退化为 auto。'
}

Write-Host ''
Write-Host 'OK: 依赖已同步，c104 补丁保持有效。' -ForegroundColor Green
if (-not $hadPatch -and -not $SkipSync) {
    Write-Host '     （本次同步前补丁已丢失，已由本脚本恢复）' -ForegroundColor Yellow
}