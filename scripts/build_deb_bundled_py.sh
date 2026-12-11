#!/bin/bash
# =============================================================================
# build_deb_bundled_py.sh
#
# 打 ems-simulate-web 的 deb 包，**内嵌完整 CPython 运行时**。
#
# 与 scripts/build_web_deb.sh 的区别
# --------------------------------
#   build_web_deb.sh      : npm 构建前端 + PyInstaller onedir，产物装到 /usr/share
#   本脚本                : 复用现成 www/ + 拷贝私有 CPython 前缀，产物装到 /opt
#
# 适用场景：目标机（如 Debian 10 / Linx）没有 node/npm，且系统 Python 版本
# 不满足 >= 3.11，也不适合现场跑 PyInstaller。此时直接带一个完整 Python 运行时
# 最省事——CPython 是可重定位的，sys.prefix 由可执行文件位置在运行时推导，
# 所以把私有前缀整体拷进包内即可，无需编译、无需改 rpath。
#
# 两条路径互不冲突，按目标环境选一条。
#
# 用法
# ----
#   # 最常见：用当前虚拟环境的 Python 当作运行时
#   ./scripts/build_deb_bundled_py.sh
#
#   # 显式指定运行时来源（推荐，避免把 dev 环境的杂物带进去）
#   ./scripts/build_deb_bundled_py.sh --python-prefix /home/zdh/data/python311
#
#   # 只组装不打包（调试目录布局）
#   ./scripts/build_deb_bundled_py.sh --stop-at stage
#
#   # 打包完自动装一遍验证
#   ./scripts/build_deb_bundled_py.sh --verify-install
#
# 前置条件
# -------
#   1. 宿主是 Debian 系（需要 dpkg-deb；建议 dpkg-deb >= 1.19，支持 --root-owner-group）
#   2. 运行时来源里的 Python 已装好本项目的全部依赖（见 pyproject.toml），
#      且 c104 是**含三态补丁**的那一版（c104.CommandStage 存在）
#   3. 仓库里已有可直接使用的 www/（本脚本不重建前端）
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# 常量
# ---------------------------------------------------------------------------
APP_NAME="ems-simulate-web"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# 安装布局（与已发布的 7.5.1 保持一致，勿随意改动——postinst/service 都依赖它）
APP_DIR="/opt/${APP_NAME}"          # 程序目录（包内路径）
DATA_DIR="/var/lib/${APP_NAME}"     # 运行数据（不打包，由 postinst 创建）
LOG_DIR="/var/log/${APP_NAME}"

BUILD_DIR="${PROJECT_ROOT}/build/build_deb_bundled"
STAGE_DIR="${BUILD_DIR}/root"
OUT_DIR="${PROJECT_ROOT}/dist"
RUNTIME_DIR="${STAGE_DIR}${APP_DIR}/runtime"

# 内嵌运行时的 Python 版本前缀（用于拼 bin/pythonX.Y 与 lib/pythonX.Y）
PY_VER="3.11"

# 打包时必须排除的目录/文件
#
# ⚠️ 这里有两个必须遵守的规则，都是踩过坑换来的：
#
# 1) 会**误伤源码**的通用名必须加根锚定（前缀 /）。
#    反例："--exclude=log" 会匹配任意层级的 log 目录，把
#    src/config/log/（源码包！）一起排掉，导致运行时报
#    ModuleNotFoundError: No module named 'src.config.log'。
#    同理 upload / plan / docs 这类词在源码里也可能出现。
#    正确写法：--exclude=/log （只匹配项目根下的 log）。
#
# 2) 只在该排除的层级上排除。__pycache__ / *.pyc 这种确实该全局排除，
#    但目录名类规则一律加根锚定。
EXCLUDES=(
    # --- 全局排除（名称为编译器/工具产物，源码里不会重名） ---
    "--exclude=__pycache__"
    "--exclude=*.pyc"
    "--exclude=*.pyo"
    "--exclude=*.egg-info"
    "--exclude=.pytest_cache"
    "--exclude=.ruff_cache"
    "--exclude=.mypy_cache"
    "--exclude=.venv"

    # --- 仅排除项目根下的这些目录（必须根锚定，见上面规则 1） ---
    "--exclude=/.git"
    "--exclude=/front"
    "--exclude=/src-tauri"
    "--exclude=/build"
    "--exclude=/dist"
    "--exclude=/resources"
    "--exclude=/tests"
    "--exclude=/debian"
    "--exclude=/scripts"
    "--exclude=/docs"
    "--exclude=/plan"
    "--exclude=/log"
    "--exclude=/upload"
    "--exclude=/.workbuddy"
)

# ---------------------------------------------------------------------------
# 输出helpers
# ---------------------------------------------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; NC='\033[0m'
step()  { echo -e "\n${BLUE}>>> $*${NC}"; }
ok()    { echo -e "  ${GREEN}OK${NC}  $*"; }
warn()  { echo -e "  ${YELLOW}WARN${NC} $*"; }
die()   { echo -e "\n${RED}错误: $*${NC}" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------------------
PYTHON_PREFIX=""
STOP_AT="deb"          # deb | stage | runtime
VERIFY_INSTALL=0
KEEP_BUILD=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --python-prefix)   PYTHON_PREFIX="$2"; shift 2 ;;
        --stop-at)         STOP_AT="$2"; shift 2 ;;
        --verify-install)  VERIFY_INSTALL=1; shift ;;
        --keep-build)      KEEP_BUILD=1; shift ;;
        -h|--help)
            sed -n '2,45p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) die "未知参数: $1（用 --help 查看用法）" ;;
    esac
done

case "$STOP_AT" in
    deb|stage|runtime) ;;
    *) die "--stop-at 只能是 deb / stage / runtime" ;;
esac

# ---------------------------------------------------------------------------
# 0. 环境自检
# ---------------------------------------------------------------------------
step "0/8 环境自检"

command -v dpkg-deb >/dev/null || die "找不到 dpkg-deb（本脚本只能在 Debian 系上跑）"
command -v rsync    >/dev/null || die "找不到 rsync"
ok "dpkg-deb $(dpkg-deb --version | head -1 | grep -oP '\d+\.\d+\.\d+' || echo '?')"

# --root-owner-group 是修正包内属主的关键。老版本没有这个选项，
# 此时只能靠 fakeroot，但 fakeroot 对 dpkg-deb 无效（它读真实属性），
# 所以这里明确告知用户风险，而不是静默产出 zdh/zdh 的包。
ROOT_OWNER_GROUP=0
if dpkg-deb --help 2>&1 | grep -q -- "--root-owner-group"; then
    ROOT_OWNER_GROUP=1
    ok "dpkg-deb 支持 --root-owner-group（包内属主可强制为 root）"
else
    warn "dpkg-deb 不支持 --root-owner-group，包内属主将是当前用户"
    warn "如需 root:root，请升级 dpkg（>= 1.19）"
fi

# 版本号以 pyproject.toml 为单一真相源
VERSION=$(grep -oP '^version\s*=\s*"\K[^"]+' "${PROJECT_ROOT}/pyproject.toml" || true)
[[ -n "$VERSION" ]] || die "无法从 pyproject.toml 读取 version"
ok "版本号 ${VERSION}"

DEB_FILE="${OUT_DIR}/${APP_NAME}_${VERSION}_amd64.deb"

# ---------------------------------------------------------------------------
# 1. 定位运行时来源
# ---------------------------------------------------------------------------
step "1/8 定位 Python 运行时来源"

if [[ -z "$PYTHON_PREFIX" ]]; then
    # 默认用当前解释器的前缀。注意 sys.prefix != sys.base_prefix 时说明在
    # venv 里，venv 前缀本身不含标准库，要退回到 base_prefix。
    PYTHON_PREFIX=$("${PYTHON_BIN:-python3}" -c '
import sys
print(sys.base_prefix if sys.prefix != sys.base_prefix else sys.prefix)
' 2>/dev/null) || die "无法获取 Python 前缀，请用 --python-prefix 显式指定"
fi

[[ -d "$PYTHON_PREFIX" ]] || die "运行时来源不存在: $PYTHON_PREFIX"
PYTHON_BIN="${PYTHON_PREFIX}/bin/python${PY_VER}"
[[ -x "$PYTHON_BIN" ]] || die "找不到 $PYTHON_BIN，该前缀不是可用的 Python ${PY_VER}"

SRC_PY_VER=$("$PYTHON_BIN" -c 'import sys; print("%d.%d.%d" % sys.version_info[:3])')
ok "来源前缀: $PYTHON_PREFIX"
ok "Python 版本: $SRC_PY_VER"

[[ "$SRC_PY_VER" == ${PY_VER}.* ]] || die "需要 Python ${PY_VER}.x，实际 ${SRC_PY_VER}"

# 项目要求 >= 3.11
"$PYTHON_BIN" -c 'import sys; sys.exit(0 if sys.version_info >= (3,11) else 1)' \
    || die "项目要求 Python >= 3.11，当前 ${SRC_PY_VER}"

# ---------------------------------------------------------------------------
# 2. 校验运行时的依赖完整性（把「漏装模块」这类问题挡在打包之前）
# ---------------------------------------------------------------------------
step "2/8 校验运行时依赖"

# 逐个试 import。这里刻意列**实际后端会用到**的模块：
#   - 前 21 个来自 pyproject.toml
#   - lxml 是已知例外：被 src/modeling/interoperability.py 静态 import 做
#     IEC61850 XSD 校验，但**没写进 pyproject.toml**，必须显式补装，
#     否则 XSD 校验会静默降级成 XSD_ENGINE_UNAVAILABLE
#   - prettytable / questionary 只被 src/create_server.py（独立交互式 CLI，
#     不在后端路径）用到，故**不要求**
#
# 注意：必须在带 LD_LIBRARY_PATH 的环境下跑，否则 dlt698 会因
# CXXABI_1.3.11 not found 误报缺失（见第 3 步说明）。
CHECK_MODULES=(
    fastapi uvicorn sqlalchemy pydantic loguru openpyxl psutil
    pymodbus serial dlt645 dlt698 scapy cryptography asyncua
    aiomqtt blinker xmltodict lxml c104 pyiec61850 pydnp3_pure
)

MISSING=()
for mod in "${CHECK_MODULES[@]}"; do
    if ! LD_LIBRARY_PATH="/usr/local/lib64:${PYTHON_PREFIX}/lib" \
         "$PYTHON_BIN" -c "import ${mod}" >/dev/null 2>&1; then
        MISSING+=("$mod")
    fi
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo -e "  ${RED}缺失模块: ${MISSING[*]}${NC}"
    die "运行时缺依赖，请先在 $PYTHON_PREFIX 里装好（pip install -e . 及 lxml）"
fi
ok "${#CHECK_MODULES[@]} 个模块全部可导入"

# c104 必须是含三态补丁的那一版，否则遥控会静默退化成 auto
HAS_STAGE=$("$PYTHON_BIN" -c '
import c104
print("yes" if hasattr(c104, "CommandStage") else "no")
' 2>/dev/null || echo "no")
if [[ "$HAS_STAGE" == "yes" ]]; then
    STAGES=$("$PYTHON_BIN" -c '
import c104
print(",".join(x for x in dir(c104.CommandStage) if not x.startswith("_")))
' 2>/dev/null)
    ok "c104 含三态补丁（CommandStage: ${STAGES}）"
else
    die "c104 缺少 CommandStage —— 三态遥控会静默退化成 auto。
     请安装 paul666chen/iec104-python@7526c3a 编译的 wheel。"
fi

# ---------------------------------------------------------------------------
# 3. 准备暂存目录
# ---------------------------------------------------------------------------
step "3/8 准备暂存目录"

rm -rf "$BUILD_DIR"
mkdir -p "$STAGE_DIR" "$OUT_DIR" "$RUNTIME_DIR"
mkdir -p "${STAGE_DIR}/DEBIAN"
mkdir -p "${STAGE_DIR}/usr/bin"
mkdir -p "${STAGE_DIR}/lib/systemd/system"
mkdir -p "${STAGE_DIR}${DATA_DIR}"
mkdir -p "${STAGE_DIR}${LOG_DIR}"
ok "清空并重建 $BUILD_DIR"

# ---------------------------------------------------------------------------
# 4. 拷贝项目文件
# ---------------------------------------------------------------------------
step "4/8 拷贝项目文件"

[[ -d "${PROJECT_ROOT}/www" ]] || die "找不到 www/。本脚本不构建前端，请先准备好 www/"
[[ -f "${PROJECT_ROOT}/config.ini" ]] || die "找不到 config.ini"

# start_back_end.py 从 sys.executable 同级找 config.ini（非 frozen 时走
# _bundled_path），data/ems.db 也被当作初始库，所以这三个必须在包内。
rsync -a "${EXCLUDES[@]}" \
    "${PROJECT_ROOT}/src" \
    "${PROJECT_ROOT}/www" \
    "${PROJECT_ROOT}/config.ini" \
    "${PROJECT_ROOT}/start_back_end.py" \
    "${PROJECT_ROOT}/pyproject.toml" \
    "${STAGE_DIR}${APP_DIR}/" 2>/dev/null || {
        # rsync 的 --exclude 对多源路径的匹配行为在不同版本上有差异，
        # 失败时退回逐项拷贝，行为更可预测
        warn "rsync 多源拷贝失败，改用逐项 cp"
        cp -a "${PROJECT_ROOT}/config.ini" "${PROJECT_ROOT}/start_back_end.py" \
              "${PROJECT_ROOT}/pyproject.toml" "${STAGE_DIR}${APP_DIR}/"
        for d in src www; do
            rsync -a "${EXCLUDES[@]}" "${PROJECT_ROOT}/${d}" "${STAGE_DIR}${APP_DIR}/"
        done
    }

# data/ 必须**白名单**拷贝，不能整个目录带进去。
# 原因：data/ 里混着大量运行时生成物（61850_cache/、device/*.cid、61850_temp 等），
# 直接把开发者本机的现场数据打进安装包是错的——这些应由 postinst 在首次安装时
# 生成，或由用户在运行时产生。
# 与 .gitignore 的规则保持一致：data/* 全忽略，只白名单 point_csv/。
mkdir -p "${STAGE_DIR}${APP_DIR}/data"
[[ -f "${PROJECT_ROOT}/data/ems.db" ]] \
    && cp -a "${PROJECT_ROOT}/data/ems.db" "${STAGE_DIR}${APP_DIR}/data/" \
    || die "缺少初始数据库 data/ems.db（postinst 靠它做首装初始化）"
# 建库脚本：运维可能要手工重建库
[[ -f "${PROJECT_ROOT}/data/ems_schema.sql" ]] \
    && cp -a "${PROJECT_ROOT}/data/ems_schema.sql" "${STAGE_DIR}${APP_DIR}/data/"
# 点位 CSV 模板（.gitignore 里唯一白名单的 data 子目录）
if [[ -d "${PROJECT_ROOT}/data/point_csv" ]]; then
    rsync -a "${EXCLUDES[@]}" \
        "${PROJECT_ROOT}/data/point_csv" "${STAGE_DIR}${APP_DIR}/data/"
fi
ok "data/ 已按白名单装载（ems.db + ems_schema.sql + point_csv/）"

# 双保险：再清一遍宿主编译缓存（rsync 排除规则已覆盖，这里兜底）
find "${STAGE_DIR}${APP_DIR}" -name "__pycache__" -type d -prune -exec rm -rf {} + 2>/dev/null || true
find "${STAGE_DIR}${APP_DIR}" -name "*.pyc" -delete 2>/dev/null || true

ok "src/ www/ data/ config.ini start_back_end.py 已就位"
ok "体积: $(du -sh "${STAGE_DIR}${APP_DIR}" | cut -f1)"

# ---------------------------------------------------------------------------
# 5. 拷贝并裁剪 Python 运行时
# ---------------------------------------------------------------------------
step "5/8 拷贝并裁剪 Python 运行时"

rsync -a "${PYTHON_PREFIX}/bin" "${PYTHON_PREFIX}/lib" "${RUNTIME_DIR}/"
# LICENSE/NOTICE 有就带上，合规需要
for f in LICENSE NOTICE; do
    [[ -f "${PYTHON_PREFIX}/${f}" ]] && cp -a "${PYTHON_PREFIX}/${f}" "${RUNTIME_DIR}/"
done

SIZE_BEFORE=$(du -sm "$RUNTIME_DIR" | cut -f1)

# 静态库：运行期完全用不到，且单个就有 50 MB+
find "$RUNTIME_DIR" -name "libpython*.a" -delete 2>/dev/null || true
# 头文件 / pkgconfig / 手册：只有编译期需要
rm -rf "${RUNTIME_DIR}/include" "${RUNTIME_DIR}/share" 2>/dev/null || true
rm -rf "${RUNTIME_DIR}/lib/pkgconfig" 2>/dev/null || true

# 清掉运行时用不到的入口脚本。保留：python3 / python3.X / pip / uvicorn /
# pymodbus 等可能被运维直接调用的。删掉：编译工具链、idle、2to3、测试脚手架。
PRUNE_BINS=(
    ccmake cmake cpack ctest ninja          # 编译工具链，来自私有 gcc/cmake 前缀
    2to3 2to3-3.11 idle3 idle3.11           # 无用的标准库工具
    pydoc3 pydoc3.11 python3.11-config python3-config
    py.test pytest                          # 测试入口
    cffi-gen-src
)
for b in "${PRUNE_BINS[@]}"; do
    rm -f "${RUNTIME_DIR}/bin/${b}"
done
# *.py 结尾的入口是 pip 生成的 script，保留可执行权限即可
find "$RUNTIME_DIR/bin" -name "*-script.py" -delete 2>/dev/null || true

# 清 __pycache__（省体积；PYTHONDONTWRITEBYTECODE=1 已在启动器里设好）
find "$RUNTIME_DIR" -name "__pycache__" -type d -prune -exec rm -rf {} + 2>/dev/null || true
find "$RUNTIME_DIR" -name "*.pyc" -delete 2>/dev/null || true
# 测试目录/静态库残留
find "$RUNTIME_DIR/lib/python${PY_VER}" -maxdepth 1 -type d \
     \( -name "test" -o -name "tests" -o -name "idlelib" -o -name "tkinter" \) \
     -prune -exec rm -rf {} + 2>/dev/null || true

# site-packages 里的编译工具链残留。
# 私有前缀当初是通过 pip 装的 cmake/ninja，它们会在 site-packages 留下
# 一整套 cmake 数据目录（几十 MB），运行期完全用不到。
SP="${RUNTIME_DIR}/lib/python${PY_VER}/site-packages"
for pkg in cmake ninja; do
    rm -rf "${SP}/${pkg}" "${SP}/${pkg}"-*.dist-info 2>/dev/null || true
done
# 第三方包自带的 tests/ 目录：不参与运行，删掉可省若干 MB。
# 注意范围限制在 site-packages，且只删名为 tests 的目录（不动 testing 工具包）。
find "$SP" -mindepth 2 -maxdepth 2 -type d -name "tests" -prune -exec rm -rf {} + 2>/dev/null || true
# .dist-info 里的 RECORD 等元数据保留（pip 卸载/审计需要），只清 __pycache__ 与 .pyc
find "$SP" -name "*.pyc" -delete 2>/dev/null || true

SIZE_AFTER=$(du -sm "$RUNTIME_DIR" | cut -f1)
ok "裁剪完成: ${SIZE_BEFORE} MB -> ${SIZE_AFTER} MB"

# 裁剪后必须仍能启动并 import 关键模块，否则前面的删除过头了
if ! "$RUNTIME_DIR/bin/python${PY_VER}" -c "import c104, fastapi, sqlalchemy" >/dev/null 2>&1; then
    die "裁剪后运行时无法 import 核心模块，请检查删除规则"
fi
ok "裁剪后自检通过（c104 / fastapi / sqlalchemy 可导入）"

if [[ "$STOP_AT" == "runtime" ]]; then
    echo -e "\n${GREEN}已按要求停在 runtime 阶段。暂存目录: ${STAGE_DIR}${NC}"
    exit 0
fi

# ---------------------------------------------------------------------------
# 6. 生成启动器 / systemd unit / DEBIAN 控制脚本
# ---------------------------------------------------------------------------
step "6/8 生成启动器与控制脚本"

# --- 启动器 ---------------------------------------------------------------
cat > "${STAGE_DIR}/usr/bin/${APP_NAME}" <<'LAUNCHER'
#!/bin/bash
# EMS Simulate Web 启动脚本（deb 包内嵌 Python 运行时）
set -e
APP_DIR=/opt/ems-simulate-web
PY=/opt/ems-simulate-web/runtime/bin/python3.11

# 数据目录：优先用 /var/lib，允许运维覆盖
export EMS_ROOT_DIR="${EMS_ROOT_DIR:-/var/lib/ems-simulate-web}"
# /usr/local/lib64 不能省：dlt698 依赖新版 libstdc++，否则
# ImportError: version 'CXXABI_1.3.11' not found
export LD_LIBRARY_PATH="/usr/local/lib64:/opt/ems-simulate-web/runtime/lib:${LD_LIBRARY_PATH:-}"
export PYTHONUNBUFFERED=1
export PYTHONDONTWRITEBYTECODE=1

mkdir -p "$EMS_ROOT_DIR"
cd "$APP_DIR"

exec "$PY" start_back_end.py "$@"
LAUNCHER
chmod 755 "${STAGE_DIR}/usr/bin/${APP_NAME}"

# --- systemd unit ---------------------------------------------------------
# 注意：不要写 StandardOutput=append:，该语法需 systemd >= 240，
# 旧版会静默失效（不报错、也不生效）。应用自己会把日志写进 $EMS_ROOT_DIR/log/。
cat > "${STAGE_DIR}/lib/systemd/system/${APP_NAME}.service" <<UNIT
[Unit]
Description=EMS Simulate Web Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${APP_DIR}
Environment=EMS_ROOT_DIR=${DATA_DIR}
Environment=PYTHONUNBUFFERED=1
Environment=LD_LIBRARY_PATH=/usr/local/lib64:${APP_DIR}/runtime/lib
ExecStart=${APP_DIR}/runtime/bin/python${PY_VER} start_back_end.py
Restart=always
RestartSec=5
# 应用自身会把日志写入 \$EMS_ROOT_DIR/log/，这里不重复重定向

[Install]
WantedBy=multi-user.target
UNIT

# --- control --------------------------------------------------------------
INSTALLED_SIZE=$(du -sk "$STAGE_DIR" | cut -f1)
cat > "${STAGE_DIR}/DEBIAN/control" <<CONTROL
Package: ${APP_NAME}
Version: ${VERSION}
Section: utils
Priority: optional
Architecture: amd64
Maintainer: Chen Dongyu <1755696012@qq.com>
Installed-Size: ${INSTALLED_SIZE}
Depends: libc6, libstdc++6
Description: EMS Simulate Web - Energy Management System Simulator
 A simulation software for EMS devices including PCS, BMS, and Meters.
 Supports Modbus TCP/RTU, IEC 104, IEC 61850 (GOOSE/Reports/SCL), and DL/T645 protocols.
 .
 Bundles a private Python 3.11 runtime, so no system Python packages are required.
CONTROL

# --- postinst -------------------------------------------------------------
# 幂等：升级时保留已有 ems.db / config.ini，只在首次安装时放初始副本
cat > "${STAGE_DIR}/DEBIAN/postinst" <<'POSTINST'
#!/bin/bash
set -e

APP_NAME="ems-simulate-web"
DATA_DIR="/var/lib/${APP_NAME}"
LOG_DIR="/var/log/${APP_NAME}"
SERVICE_NAME="${APP_NAME}.service"
APP_DIR="/opt/${APP_NAME}"

case "$1" in
    configure)
        mkdir -p "$DATA_DIR" "$LOG_DIR"
        # 首次安装才放初始配置与数据库；升级时一律保留现场数据
        if [ ! -f "$DATA_DIR/config.ini" ] && [ -f "$APP_DIR/config.ini" ]; then
            cp "$APP_DIR/config.ini" "$DATA_DIR/config.ini"
        fi
        if [ ! -f "$DATA_DIR/data/ems.db" ] && [ -f "$APP_DIR/data/ems.db" ]; then
            mkdir -p "$DATA_DIR/data"
            cp "$APP_DIR/data/ems.db" "$DATA_DIR/data/ems.db"
        fi
        mkdir -p "$DATA_DIR/data"
        chmod 755 /usr/bin/${APP_NAME}

        if command -v systemctl >/dev/null 2>&1 && systemctl --version >/dev/null 2>&1; then
            systemctl daemon-reload >/dev/null 2>&1 || true
            systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1 || true
            systemctl restart "${SERVICE_NAME}" >/dev/null 2>&1 || true
            echo "  已通过 systemd 启用并启动 ${SERVICE_NAME}"
        else
            echo "  注意：本机 systemd 不可用，请手动启动："
            echo "      sudo ${APP_NAME}"
        fi

        echo ""
        echo "  ${APP_NAME} 安装完成"
        echo "    数据目录: ${DATA_DIR}"
        echo "    日志目录: ${LOG_DIR}"
        echo "    Web 界面: http://<本机IP>:8991"
        echo ""
        ;;
    abort-upgrade|abort-remove|abort-deconfigure)
        ;;
    *)
        echo "postinst called with unknown argument \`$1'" >&2
        exit 1
        ;;
esac
exit 0
POSTINST

# --- prerm ----------------------------------------------------------------
cat > "${STAGE_DIR}/DEBIAN/prerm" <<'PRERM'
#!/bin/bash
set -e

APP_NAME="ems-simulate-web"
SERVICE_NAME="${APP_NAME}.service"

case "$1" in
    remove|upgrade|deconfigure)
        if command -v systemctl >/dev/null 2>&1; then
            systemctl stop "${SERVICE_NAME}" 2>/dev/null || true
            systemctl disable "${SERVICE_NAME}" 2>/dev/null || true
        fi
        ;;
    failed-upgrade)
        ;;
    *)
        echo "prerm called with unknown argument \`$1'" >&2
        exit 1
        ;;
esac
exit 0
PRERM

# --- postrm ---------------------------------------------------------------
# 注意：purge 才删数据，remove 保留 /var/lib（用户的数据库不该被卸载带走）
cat > "${STAGE_DIR}/DEBIAN/postrm" <<'POSTRM'
#!/bin/bash
set -e

APP_NAME="ems-simulate-web"

case "$1" in
    purge)
        rm -rf "/var/lib/${APP_NAME}"
        rm -rf "/var/log/${APP_NAME}"
        ;;
    remove|upgrade|failed-upgrade|abort-install|abort-upgrade|disappear)
        ;;
    *)
        echo "postrm called with unknown argument \`$1'" >&2
        exit 1
        ;;
esac
exit 0
POSTRM

chmod 755 "${STAGE_DIR}/DEBIAN/postinst" "${STAGE_DIR}/DEBIAN/prerm" "${STAGE_DIR}/DEBIAN/postrm"
chmod 644 "${STAGE_DIR}/DEBIAN/control"
ok "启动器 / systemd unit / control / postinst / prerm / postrm 已生成"

if [[ "$STOP_AT" == "stage" ]]; then
    echo -e "\n${GREEN}已按要求停在 stage 阶段。暂存目录: ${STAGE_DIR}${NC}"
    exit 0
fi

# ---------------------------------------------------------------------------
# 7. 打包前检查
# ---------------------------------------------------------------------------
step "7/8 打包前检查"

# 7.1 符号隔离：这是当初 std::bad_cast 的根因
#     _c104 若动态链接 libstdc++，而 _pyiec61850 也动态链接，进程里就会有两份
#     std::type_info 和两套异常运行时，跨模块 dynamic_cast 会抛 bad_cast。
#     正确状态：_c104 **不**依赖 libstdc++（静态链接），且只导出 PyInit__c104。
C104_SO=$(find "$RUNTIME_DIR" -name "_c104*.so" -print -quit)
[[ -n "$C104_SO" ]] || die "运行时里找不到 _c104*.so"
if command -v readelf >/dev/null 2>&1; then
    if readelf -d "$C104_SO" 2>/dev/null | grep -q "libstdc++"; then
        die "_c104.so 动态链接了 libstdc++，会与 _pyiec61850 冲突导致 std::bad_cast。
     请用 --exclude-libs,ALL + --version-script 重新编译 c104。"
    fi
    EXPORTED=$(nm -D --defined-only "$C104_SO" 2>/dev/null | wc -l)
    if [[ "$EXPORTED" -ne 1 ]]; then
        warn "_c104.so 导出符号数为 ${EXPORTED}，期望 1（PyInit__c104）"
    else
        ok "符号隔离正确：_c104 未链接 libstdc++，导出符号恰 1 个"
    fi
else
    warn "找不到 readelf，跳过符号隔离检查"
fi

# 7.2 关键路径存在性
for p in \
    "${STAGE_DIR}${APP_DIR}/start_back_end.py" \
    "${STAGE_DIR}${APP_DIR}/config.ini" \
    "${STAGE_DIR}${APP_DIR}/data/ems.db" \
    "${STAGE_DIR}${APP_DIR}/www/index.html" \
    "${STAGE_DIR}${APP_DIR}/src/__init__.py" \
    "${STAGE_DIR}${APP_DIR}/runtime/bin/python${PY_VER}" \
    "${STAGE_DIR}/usr/bin/${APP_NAME}" \
    "${STAGE_DIR}/lib/systemd/system/${APP_NAME}.service"
do
    [[ -e "$p" ]] || die "暂存目录缺少: $p"
done
ok "关键路径齐全"

# 7.3 不该出现的东西
if find "$STAGE_DIR${APP_DIR}/src" -name "*.pyc" -print -quit | grep -q .; then
    die "src/ 里混入了 .pyc"
fi
ok "无宿主编译缓存"

# 7.3b data/ 里不能有运行时生成物（这些会在用户机器上由程序自己建）
LEAKED=""
for bad in 61850_cache 61850_temp 61850icd device; do
    [[ -e "${STAGE_DIR}${APP_DIR}/data/${bad}" ]] && LEAKED="${LEAKED} ${bad}"
done
[[ -n "$LEAKED" ]] && die "data/ 里混入了运行时目录:${LEAKED}（应在白名单之外）"
ok "data/ 干净（无运行时生成目录）"

# 7.3c 编译工具链不该进包
if [[ -d "${RUNTIME_DIR}/lib/python${PY_VER}/site-packages/cmake" ]]; then
    die "runtime 里残留 site-packages/cmake"
fi
ok "无编译工具链残留"

# 7.3d 源码包完整性——防止排除规则误伤
# 踩过的坑："--exclude=log" 把 src/config/log/ 排掉了，包能打出来，
# 但运行时报 ModuleNotFoundError。所以这里用「源码里每个含 __init__.py 的
# 目录，包里必须也有」来做结构化比对，比逐个写死路径更可靠。
MISSING_PKGS=()
while IFS= read -r init_file; do
    rel="${init_file#"${PROJECT_ROOT}/"}"        # 相对项目根，如 src/config/log/__init__.py
    if [[ ! -f "${STAGE_DIR}${APP_DIR}/${rel}" ]]; then
        MISSING_PKGS+=("$(dirname "$rel")")
    fi
done < <(find "${PROJECT_ROOT}/src" -name "__init__.py" -type f 2>/dev/null)

if [[ ${#MISSING_PKGS[@]} -gt 0 ]]; then
    echo -e "  ${RED}以下源码包未打进安装包:${NC}"
    printf '    %s\n' "${MISSING_PKGS[@]}"
    die "排除规则误伤了源码包，请检查 EXCLUDES（目录名类规则必须根锚定，如 --exclude=/log）"
fi
ok "源码包完整（src 下所有 __init__.py 均在包内）"

# 7.4 Maintainer script 语法
for s in postinst prerm postrm; do
    bash -n "${STAGE_DIR}/DEBIAN/${s}" || die "${s} 语法错误"
done
bash -n "${STAGE_DIR}/usr/bin/${APP_NAME}" || die "启动器语法错误"
ok "shell 脚本语法检查通过"

# 7.5 不打包运行数据（/var/lib 由 postinst 建）
if [[ -n "$(ls -A "${STAGE_DIR}${DATA_DIR}" 2>/dev/null)" ]]; then
    warn "${DATA_DIR} 非空，将被打进包内。确认这是预期行为？"
fi

# ---------------------------------------------------------------------------
# 8. 生成 .deb
# ---------------------------------------------------------------------------
step "8/8 生成 .deb"

mkdir -p "$OUT_DIR"
DEB_ARGS=(-Zxz --build)
# --root-owner-group 才是强制 root:root 的正确方式；
# fakeroot + chown 无效（dpkg-deb 读真实文件属性）
[[ "$ROOT_OWNER_GROUP" -eq 1 ]] && DEB_ARGS=(--root-owner-group "${DEB_ARGS[@]}")

dpkg-deb "${DEB_ARGS[@]}" "$STAGE_DIR" "$DEB_FILE" >/dev/null 2>&1 \
    || dpkg-deb "${DEB_ARGS[@]}" "$STAGE_DIR" "$DEB_FILE"

[[ -f "$DEB_FILE" ]] || die "deb 生成失败"

DEB_SIZE=$(du -h "$DEB_FILE" | cut -f1)
ENTRIES=$(dpkg-deb -c "$DEB_FILE" 2>/dev/null | wc -l)
SHA256=$(sha256sum "$DEB_FILE" | cut -d' ' -f1)

echo ""
echo -e "${GREEN}========== 构建成功 ==========${NC}"
echo "  文件      : $DEB_FILE"
echo "  大小      : $DEB_SIZE"
echo "  条目数    : $ENTRIES"
echo "  装后占用  : $(dpkg-deb -f "$DEB_FILE" Installed-Size) KB"
echo "  sha256    : $SHA256"
echo ""
echo "  安装: sudo dpkg -i $DEB_FILE"
echo "  卸载: sudo dpkg -r $APP_NAME        （保留 /var/lib 数据）"
echo "  清除: sudo dpkg -P $APP_NAME        （含数据）"
echo ""

# 属主核对（--root-owner-group 生效验证）
if [[ "$ROOT_OWNER_GROUP" -eq 1 ]]; then
    BAD=$(dpkg-deb -c "$DEB_FILE" 2>/dev/null | awk '{print $2}' | grep -v '^root/root$' | head -3 || true)
    if [[ -z "$BAD" ]]; then
        ok "包内所有条目属主均为 root:root"
    else
        warn "存在非 root:root 属主: $BAD"
    fi
fi

# ---------------------------------------------------------------------------
# 可选：装一遍验证
# ---------------------------------------------------------------------------
if [[ "$VERIFY_INSTALL" -eq 1 ]]; then
    step "附加：覆盖安装验证"

    echo "  （需要 sudo，会短暂中断正在运行的服务）"
    sudo systemctl stop "${APP_NAME}" 2>/dev/null || true
    sleep 1
    sudo dpkg -i "$DEB_FILE" 2>&1 | tail -6
    sudo systemctl daemon-reload 2>/dev/null || true
    sudo systemctl start "${APP_NAME}" 2>/dev/null || true

    # 等 8991 起来，最多 30s
    UP=0
    for i in $(seq 1 30); do
        if ss -ltn 2>/dev/null | grep -q ':8991'; then UP=$i; break; fi
        sleep 1
    done
    if [[ "$UP" -gt 0 ]]; then
        ok "8991 已监听（用时 ${UP}s）"
    else
        die "8991 未监听，安装后启动失败"
    fi

    # health 自检
    if command -v curl >/dev/null 2>&1; then
        sleep 1
        CODE=$(curl -s -o /dev/null -w '%{http_code}' -m 10 http://127.0.0.1:8991/api/health || echo 000)
        [[ "$CODE" == "200" ]] && ok "health 返回 200" || die "health 返回 $CODE"
    fi
fi

if [[ "$KEEP_BUILD" -eq 0 ]]; then
    step "清理暂存目录"
    rm -rf "$BUILD_DIR"
    ok "已删除 $BUILD_DIR（用 --keep-build 可保留）"
fi

echo -e "\n${GREEN}完成。${NC}"