<#
.SYNOPSIS
    同步 Python 依赖，同时保住本地编译的 c104 补丁 wheel。

.DESCRIPTION
    本项目依赖 c104 的一个本地补丁（新增 c104.CommandStage，用于 IEC104
    遥控「预置 / 执行」三态）。pyproject.toml 的 [tool.uv.sources] 现已指向
    本项目维护的 fork `paul666chen/iec104-python`，该 fork 的固定提交本身
    就含三态补丁，因此 `uv sync` 解出的版本是「正确的」，不会再像以前
    （指向 600888 上游）那样把三态能力静默退化成 auto。

    但 `uv sync` 会**从源码重新编译** c104（需要 cmake ≥3.15 + 支持 C++20 的
    编译器，Windows 上还要 VS 工具链），耗时且依赖重的环境容易失败。本脚本
    因此仍然保留：优先用本地已编译好的 wheel 覆盖回去，省掉一次原生编译。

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

# 合并了 Fraunhofer 上游之后，期望的是 2.3.0 及以上（既带 fork 的
# CommandStage，也带上游的 TlsEventLevel）。若只校验 CommandStage，
# 装回旧的 2.2.2 补丁 wheel 也会被判为通过。
function Test-MergedUpstream {
    $code = 'import c104, sys; sys.exit(0 if hasattr(c104, "TlsEventLevel") else 1)'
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
    # --force-reinstall 先删旧文件再写新文件，中途失败会留下半个包
    # （只剩 _c104*.pyd、丢掉 __init__.py），此后 `import c104` 直接报
    # cannot import name 'Quality'。最常见的原因是 .pyd 正被别的 python
    # 进程占用（os error 5）。重试前请先关掉那些进程。
    Write-Host ''
    Write-Host '  ⚠ 安装中断，c104 包可能已损坏。' -ForegroundColor Red
    Write-Host '    若 import c104 报 cannot import name / unknown location：' -ForegroundColor Yellow
    Write-Host '      a) 关掉所有占用 c104 的 python 进程（pytest、后端服务等）;' -ForegroundColor Yellow
    Write-Host '      b) 重新执行本脚本（加 -SkipSync 即可，不必重跑 uv sync）。' -ForegroundColor Yellow
    throw "c104 wheel 安装失败 (exit $LASTEXITCODE)"
}

# ------------------------------------------------------------------- 校验
Write-Step '校验 c104.CommandStage…'
if (-not (Test-CommandStage)) {
    throw 'c104.CommandStage 不存在 —— 补丁未生效，IEC104 三态遥控会退化为 auto。'
}

Write-Step '校验上游合并特性 (TlsEventLevel)…'
if (-not (Test-MergedUpstream)) {
    Write-Host '    警告：当前 c104 缺 TlsEventLevel，说明装的是合并 Fraunhofer 上游' -ForegroundColor Yellow
    Write-Host '          之前的旧 wheel（2.2.2）。请改用含上游合并的 wheel 重装。' -ForegroundColor Yellow
}

Write-Host ''
Write-Host 'OK: 依赖已同步，c104 补丁保持有效。' -ForegroundColor Green
if (-not $hadPatch -and -not $SkipSync) {
    Write-Host '     （本次同步前补丁已丢失，已由本脚本恢复）' -ForegroundColor Yellow
}