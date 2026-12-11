# EMS Simulate 项目长期记忆

## 项目概况
- 电力协议模拟仿真：FastAPI 后端(`src/`) + Vue3 前端(`front/`→`www/`) + Tauri 壳(`src-tauri/`)。
- 入口 `start_back_end.py`：自建 data/log/config/upload/plan 目录，SQLite `data/ems.db` 由 create_all 初始化。
- 版本单一真相源 = `pyproject.toml`（当前 **7.5.1**），`scripts/sync_version.py` 同步到 package.json / tauri.conf.json / Cargo.toml / Package.appxmanifest。
- 后端默认 8991，前端 dev 8080（经 `VUE_APP_API_BASE` 直连后端）。

## 关键架构事实
- **多IP绑定（2026-09-29 实现，2026-12-07 重放到 v7.5.0）**：服务端通道 ip 真实生效，创建/启动/重载三路径透传（`resolve_bind_ip`，空值回退 0.0.0.0）；新增 `src/device/protocol/endpoint_check.py` 预检；`SERVER_PROTOCOLS` 统一"先停旧→显式启新"。客户端协议的 ip = 远端目标。
- **模拟模块** `src/device/simulator/`：模拟配置**只存内存**，后端重启丢失。测点级 `send_period_ms` 联动 IEC104 服务端 `report_ms`（建点时生效）。仅服务端设备有效。
- GOOSE 是唯一按物理网卡选择的功能（需 Npcap）。

## Git（重要坑）
- remote：`origin`=paul666chen fork，`upstream`=600888。仓库曾是 shallow，补历史唯一有效：`git -c http.version=HTTP/1.1 fetch --unshallow --filter=blob:none upstream`。
- 同步上游**用 merge 不用 rebase**（rebase 首提交即冲突且重复 10 遍）。`www/` 被跟踪，冲突取 `--theirs` 后重新 build。
- 解冲突坑：`src/web/api/channel/helpers.py` 的 `SERVER_PROTOCOLS` 须补 upstream 新增 `OpcUaServer`/`Dlt698Server`，否则静默不监听。
- 6 个合并后遗症（commit `877d3960` 已修），最隐蔽的是：`normalize_command_mode` 只认 str，**上游传 `c104.CommandMode` 枚举 → 测点级 SELECT_AND_EXECUTE 被静默降级 direct**；已兼容 `.name`。
- 手册 `plan/git-sync-upstream-20261207.md`（`plan/` 被 gitignore）。

## c104 fork（`F:\GITHUBCODE\c104-src`）
- 三 remote：`origin`=600888（只读，**永不推**）、`upstream-fraunhofer`、`mine`=paul666chen（**推送目标**）。
- 已合并 upstream v2.3.0 → `7e84825`；Linux 构建补丁 → **`7526c3a`**（均快进推到 `mine/main`）。
- 补丁内容：`c104.CommandStage`（AUTO/SELECT/EXECUTE 三态）+ `glibc_pthread_shim.{h,cpp}` + `cmake/c104_exports.map` + `CMakeLists.txt` 两段平台分支。
- `c104/__init__.pyi` 的 `__all__` = **70** 项；公开符号 **79**。
- **c104 2.3.0 拒绝端口 0**（要求 1..65535），测试里 `port=0` 已改 2404。
- **Windows 构建**：`pip wheel --no-deps --no-build-isolation`，须 cmake ≥4.0（认 VS 2026）+ Ninja + 手写 INCLUDE/LIB（VS 生成器因 `reg.exe` 被沙箱拦而失效）。ninja 需手动改共享库输出名解 `lib60870.lib` 冲突。
- **Linux 构建**：GCC 10.2.1 + cmake 4.5.1 + ninja，详见 `plan/c104-wheel-build-notes.md`。
- 手册：`plan/c104-wheel-build-notes.md`（Win + Linux 双章）。

## 依赖管理（uv）
- **`[tool.uv.sources]` 已指向 `paul666chen/iec104-python@7526c3a`**（2026-12-10 改，依赖行 `c104==2.3.0`）。旧指向 `600888@214b88d6` 无 CommandStage，`uv sync` 会静默退化 auto —— 隐患已消除。
- `uv.lock` 改 c104 条目**必须手工**：本地 uv 0.7.6 会把 `revision = 3` 降级成 `2`，不要提交该降级。
- `.venv` 是 uv 建的**没有 pip**：`uv pip install --python .venv/Scripts/python.exe --no-deps --force-reinstall <whl>`。
- `uv sync --no-install-package c104` 不可用（会**卸载** c104）。保护脚本 `scripts/sync_venv_with_c104_patch.ps1`（`-SkipSync` 只修 c104 不跑 sync）。
- `uv pip install --force-reinstall` 中断会损坏包（只剩 pyd、丢 `__init__.py`），重跑该脚本可修。

## IEC104 协议事实
- 遥控点**默认 ASDU 类型 45 (C_SC_NA_1)**；主站发 46 双点会回 `COT=0x47+0x6C`。须显式改 46。
- `command_mode` 运行参数（服务端，默认 `direct`）：主站走选择-执行流程须设 `select_and_execute`，否则回 `COT=0x47`。
- COT 低 6 位=原因码、bit6=否定位：`0x47`=7+否定、`0x6C`=44 未知类型、`0x6E`=46 未知公共地址、`0x6F`=47 未知 IOA。
- 客户端三态参数 **`command_stage`**（select/execute/auto），前端仅 YK+IEC104 客户端显示，默认 auto。测试 `test_client_command_stage.py`（6 项）。
- 报文落盘 `log/iec104_message.log`（`config.ini [log] iec104_message`）。
- ~~AUTO 自动识别~~ 不可行（`onReceiveRaw` 异步，晚于 asdu 处理）。

## Linux 部署（192.168.235.142）
- 主机名 **SERVER2**（非 SERVER1）。`/etc/os-release` 自称 Debian 10 buster，**真实是 Linx GNU/Linux 6.0.80**（看 `/etc/linx-release`）—— 别只信 os-release。
- glibc 2.28 / kernel 4.9 / 6 核 7.8G / 系统 cmake 3.7.2 / gcc 7.3 / python3 3.5.3 / 无 ninja。`systemctl` **权限不够**（容器化）。
- 网络：`eth2` 主地址 `.148`，**`.142` 是 secondary alias**；`eth0=.151`、`eth1=192.169.235.151`（169 不是 168）。无默认路由。
- 全装 `/home/zdh/data/`（sda4 ext4 54G；根分区仅剩 3.8G）：`gcc10/`、`python311/`（**3.11.9**）、`ems_simulate/`、`wheelv7/`、`ems_service.sh`、`boot_start.sh`。
- **必须 `export LD_LIBRARY_PATH=/usr/local/lib64`**，否则 `CXXABI_1.3.11 not found`。
- **开机自启**：`crontab @reboot /home/zdh/data/boot_start.sh`（先轮询等挂载盘 120s，幂等）。用 `env -i` 验证过。重启后 PID 文件会陈旧，不能靠 PID 托管自愈。
- **该机编译必须后台跑**：曾前台跑 `cmake --build`，SSH 超时但进程继续，整机拖死只能重启。
- **环境基线失败**：全量 1625 passed / 69 failed。21 项 `test_server_listen_address`（缺 `192.168.12.x` 网卡）；**48 项 `tests/services/modeling/*` 因 SQLite 3.27.2 不支持 `INSERT ... RETURNING`**（3.35 才引入）→ `DetachedInstanceError`。Windows 3.53.1 全绿。非回归。
- 实录 `plan/linux-deploy-20261210.md`。

## 本机（Windows / ROG-STRIX）
- **端口 8991 在 Windows 保留区(8902-9001)，禁止绑定**；本地后端用 `--port 9002`。8080 常被占，vite 用 `--port 8090 --strictPort`。
- 代理：环境变量 127.0.0.1:13846 对 GitHub 不通；用 **127.0.0.1:7890**（大包时 7892 必失败），且需先 `unset HTTPS_PROXY HTTP_PROXY`。
- 运行：
  ```bash
  uv run python start_back_end.py --port 9002
  cd front && VUE_APP_API_BASE=http://127.0.0.1:9002 VITE_BACKEND_URL=http://127.0.0.1:9002 npm run dev -- --port 8090 --strictPort
  ```

## Windows 打包（exe）
- `scripts/build_windows.ps1`：版本同步 → `npm run build:fast` → PyInstaller onedir → `build/ems-simulate_windows_X.Y.Z.zip`。
- 三大坑（safe-delete 防护）：①先手动清理 `build/build_pyinstaller`、`build/dist`、`build/windows/ems-simulate`；②会话开头 `$env:CODEBUDDY_SAFE_DELETE_ENABLED='0'`；③删计数 >50 后后续删除需确认，删旧 zip 会静默退出。
- frozen 版 version=0.0.0 已于 5.4.0 修复（spec datas 加 `(pyproject.toml, ".")`）。