"""三态遥控端到端验证（在 VM 上用安装包内嵌运行时执行）。

## 三态的真实语义（依据本项目源码，勿按 IEC104 常识臆测）

`src/proto/iec104/iec104client.py`:
  IEC104_COMMAND_STAGE_AUTO    = "auto"
  IEC104_COMMAND_STAGE_SELECT  = "select"
  IEC104_COMMAND_STAGE_EXECUTE = "execute"
  IEC104_COMMAND_STAGES        = (...)

  normalize_command_stage() 归一化 -> _C104_STAGE_MAP 映射为
  c104.CommandStage.AUTO / SELECT / EXECUTE -> point.transmit(stage=...)

  当 c104 不含三态补丁时 `_C104_STAGE_MAP` 为空，
  `_transmit_command()` 回退成 `point.transmit(cause)`（只有 AUTO 行为），
  且 `supports_command_stage()` 返回 False —— 这正是「退化为 auto」的判据。

另有一个**正交**的概念 `iec_command_mode`（点级工作流）：
  src/enums/points/iec104_command_mode.py: DIRECT / SELECT_AND_EXECUTE
  映射为 c104.CommandMode.DIRECT / SELECT_AND_EXECUTE，
  决定 auto 展开成「单帧执行」还是「预置+执行」。

## 本脚本验证什么

判据不依赖「关联遥信点是否变化」——本设备点表里遥控点（如 PCS启动
IOA=24577）是独立点，没有 related_io_address 关联到遥信点，协议层不会
回写任何遥信，所以拿遥信变化做断言是错的。

改用协议层可观测的三件事：
  1. `supports_command_stage()` 为 True（补丁在位，不是 auto 退化）
  2. 三种 stage 调用 `transmit(stage=...)` 都不抛 TypeError（参数被接受）
  3. 从站对 select / execute 的应答不同（S/E 位差异的直接后果）

第 3 项需要读从站日志（脚本内拿不到 APCI 原始字节），由调用方执行：
  grep C_SC_NA_1 /var/lib/ems-simulate-web/log/iec104_message.log | tail
  帧尾 0x80 => S/E=1（select），0x00 => S/E=0（execute）

用法：
  LD_LIBRARY_PATH=/usr/local/lib64:/opt/ems-simulate-web/runtime/lib \
  /opt/ems-simulate-web/runtime/bin/python3.11 vm_three_state_test.py
"""

from __future__ import annotations

import sys
import time

import c104

# 直接复用项目自己的三态归一化逻辑，避免脚本与实现漂移
sys.path.insert(0, "/opt/ems-simulate-web")

HOST = "127.0.0.1"
PORT = 2404
COMMON_ADDRESS = 1
CMD_IOA = 24577  # PCS启动，C_SC_NA_1

RESULTS: list[tuple[str, bool, str]] = []


def record(name: str, ok: bool, detail: str = "") -> None:
    RESULTS.append((name, ok, detail))
    print(f"  {name:<20} -> {'PASS' if ok else 'FAIL'}  {detail}", flush=True)


def wait_connected(conn: c104.Connection, timeout: float = 10.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if conn.is_connected:
            return True
        time.sleep(0.1)
    return False


def main() -> int:
    c104.disable_debug(c104.Debug.All)

    # ---- 0) 补丁在位性：这是三态能否生效的前提 ----
    try:
        from src.proto.iec104.iec104client import (  # noqa: PLC0415
            IEC104_COMMAND_STAGE_AUTO,
            IEC104_COMMAND_STAGE_EXECUTE,
            IEC104_COMMAND_STAGE_SELECT,
            IEC104_COMMAND_STAGES,
            normalize_command_stage,
            supports_command_stage,
        )
    except Exception as exc:  # noqa: BLE001
        print(f"导入项目三态模块失败: {type(exc).__name__}: {exc}", flush=True)
        return 2

    has_patch = supports_command_stage()
    record(
        "0) 三态补丁在位",
        has_patch,
        f"supports_command_stage()={has_patch} stages={IEC104_COMMAND_STAGES}",
    )
    # 归一化：非法值必须回落 auto，合法值必须原样保留（大小写不敏感）
    norm_ok = (
        normalize_command_stage(None) == IEC104_COMMAND_STAGE_AUTO
        and normalize_command_stage("SELECT") == IEC104_COMMAND_STAGE_SELECT
        and normalize_command_stage(" execute ") == IEC104_COMMAND_STAGE_EXECUTE
        and normalize_command_stage("bogus") == IEC104_COMMAND_STAGE_AUTO
    )
    record("0b) 归一化逻辑", norm_ok, "None/大写/带空格/非法值 四种输入")

    # ---- 建链 ----
    client = c104.Client(tick_rate_ms=100, command_timeout_ms=5000)
    client.start()
    conn = client.add_connection(ip=HOST, port=PORT)
    if conn is None:
        print("add_connection 返回 None", flush=True)
        client.stop()
        return 2
    conn.connect()

    print(f"\n连接 {HOST}:{PORT} ...", flush=True)
    if not wait_connected(conn):
        print("连接失败：从站未响应", flush=True)
        client.stop()
        return 2
    print("已连接\n", flush=True)

    station = conn.get_station(common_address=COMMON_ADDRESS)
    if station is None:
        station = conn.add_station(common_address=COMMON_ADDRESS)
    if station is None:
        print("取不到也建不出 station", flush=True)
        client.stop()
        return 2

    if station.get_point(io_address=CMD_IOA) is None:
        station.add_point(io_address=CMD_IOA, type=c104.Type.C_SC_NA_1)
    cmd = station.get_point(io_address=CMD_IOA)
    if cmd is None:
        print("建不出遥控点", flush=True)
        client.stop()
        return 2

    # ---- 1) 三种 stage 均被 c104 接受（不抛 TypeError、返回 bool）----
    for label, stage in (
        ("1) select", c104.CommandStage.SELECT),
        ("2) execute", c104.CommandStage.EXECUTE),
        ("3) auto", c104.CommandStage.AUTO),
    ):
        cmd.command_mode = c104.CommandMode.SELECT_AND_EXECUTE
        cmd.info = c104.SingleCmd(on=True, qualifier=c104.Qoc.SHORT_PULSE)
        try:
            sent = cmd.transmit(cause=c104.Cot.ACTIVATION, stage=stage)
            record(label, isinstance(sent, bool), f"transmit 返回 {sent}（未抛 TypeError）")
        except TypeError as exc:
            record(label, False, f"transmit 不接受 stage 参数: {exc}")
        except Exception as exc:  # noqa: BLE001
            record(label, False, f"{type(exc).__name__}: {exc}")
        time.sleep(1.5)

    client.stop()

    print("\n=== 汇总 ===", flush=True)
    failed = sum(1 for _, ok, _ in RESULTS if not ok)
    for name, ok, detail in RESULTS:
        print(f"  {name:<20} {'PASS' if ok else 'FAIL'}  {detail}")
    print(f"\n{len(RESULTS) - failed}/{len(RESULTS)} 通过", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())