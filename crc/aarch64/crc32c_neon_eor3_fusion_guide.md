# ISA-L ARM64 CRC32C NEON 8-Lane 指令融合与调度优化说明及 Apple M5 运行指南

本文档记录 `crc/aarch64/crc32_iscsi_neon_eor3.S` 的最新改动、微架构设计依据，以及在 Apple M5（macOS）上的编译、反汇编验证、正确性测试与性能基准运行步骤。

## 1. 改动背景与设计目标

原有 `crc32_iscsi_neon_eor3.S` 基线直接参考 SVE2 的 8-lane（每轮 128 字节）分组结构（`8×PMULL2 → 8×PMULL → 8×EOR3`）。该排布存在两点局限：

1. **寄存器压力与栈溢出**：同时存活 8 个 `pmull2` 临时结果，超出 AArch64 7 个空闲 caller-saved 向量寄存器（`v16, v6, v5, v28–v31`），被迫在主循环外额外保存/恢复 callee-saved 寄存器 `d8`。
2. **无法触发 Apple Silicon 宏指令融合**：根据 [Dougall Johnson 对 Apple Silicon 微架构的实测文档](https://dougallj.github.io/applecpu/firestorm.html) 与 [LLVM `AArch64MacroFusion.cpp`](https://github.com/llvm/llvm-project/blob/main/llvm/lib/Target/AArch64/AArch64MacroFusion.cpp)，Apple Silicon 支持 `PMULL`/`PMULL2` 与**两输入 `EOR`** 融合（需满足操作数模式 `A, B, C ; A, A, D` 或 `A, B, C ; A, D, A`），但三输入 `EOR3` 不参与该融合。

本次改动在**严格控制外部变量**（完整保留基线的 8 条 `prfm`、8 条 `ldr q20..q27`、常量表与尾处理 `crc32_iscsi_crc_ext`）的前提下，通过编译期宏开关在同一份 `.S` 文件中提供两套可对比的计算调度方案。

## 2. 核心改动对比

| 维度 | 原基线 (`8,8,8` 分组 EOR3) | 不融合优化版 (`FUSION=0`) | 指令融合优化版 (`FUSION=1`, 默认) |
| :--- | :--- | :--- | :--- |
| 计算指令组合 | `pmull2` + `pmull` + `eor3` | `pmull2` + `pmull` + `eor3` | `pmull2+eor` + `pmull+eor` |
| 主循环调度方式 | `8×pmull2 → 8×pmull → 8×eor3` | 按 lane 紧凑 `pmull2 → pmull → eor3` | 4+4 分组 `4×(pmull2+eor) → 4×(pmull+eor)` |
| 每 128 B 向量算术指令数 | 24 条 | 24 条 | 32 条（Apple Silicon 融合为 16 个 μop） |
| 尾折叠 `crc32c_fold_into` | `pmull2` + `pmull` + `eor3` | `pmull2` + `pmull` + `eor3` | 2 对融合 `pmull2+eor` / `pmull+eor` |
| 临时寄存器与栈保存 | 8 个临时寄存器，需 `str/ldr d8` | 7 个 caller-saved，**零栈溢出** | 7 个 caller-saved，**零栈溢出** |
| `prfm` / `ldr` / 常量表 | 8×`prfm` + 8×`ldr q20..q27` | 与基线完全一致 | 与基线完全一致 |

### 2.1 编译期宏开关

- **`CRC32C_NEON_PMULL_EOR_FUSION`**（默认 `1`）
  - `1`：启用 4+4 分组 `PMULL2+EOR` / `PMULL+EOR` 融合版，主循环 16 对与 `crc32c_fold_into` 均严格满足 `A, B, C ; A, A, D` 模式；先发射 4 路独立的 `pmull2+eor` 再发射对应的 4 路 `pmull+eor`，兼顾 4 路 SIMD 并行度与单 lane 内的 RAW 延迟隐藏。
  - `0`：启用按 lane 紧凑排布的 `EOR3` 优化版（参考 SVE2 `g1` 思路），缩短临时寄存器生命周期，避免与 `d8` 栈保存冲突。
- **`CRC32C_NEON_FUNC_NAME`**（默认 `crc32_iscsi_neon_eor3`）
  - 允许在编译时重命名导出符号（通过两层宏展开 `CRC32C_CDECL_EXPAND` 兼容 macOS `__APPLE__` 下 `cdecl()` 自动加下划线前缀），方便将两个版本同时链接进同一份基准程序。

### 2.2 `crc32c_fold_into` 融合实现细节

在融合模式下，`crc32c_fold_into from, to` 改写为：

```asm
pmull2  v16.1q, \from\().2d, v0.2d
eor     v16.16b, v16.16b, \to\().16b
pmull   \to\().1q, \from\().1d, v0.1d
eor     \to\().16b, \to\().16b, v16.16b
```

由于 `Lneon_eor3_fold_eight` 中所有调用均满足 `\from != \to`，第 2 条 `eor` 先读取原始 `\to` 并与高位乘积融合写入 `v16`，第 3 条 `pmull` 直接将低位乘积写入 `\to`，从而使第 4 条 `eor \to, \to, v16` 也严格命中 `A, B, C ; A, A, D` 融合条件。

## 3. Makefile 兼容性

`crc/aarch64/crc32_iscsi_neon_eor3.S` 已包含在 `lsrc_aarch64` 中，且默认导出符号仍为 `crc32_iscsi_neon_eor3`，因此**直接替换文件即可编译，无需修改 `Makefile.am` 或 dispatcher**。

## 4. Apple M5（macOS）编译与运行步骤

### 4.1 首次配置与构建

在仓库根目录执行（如已运行过 `./autogen.sh` 与 `./configure` 可跳过）：

```bash
./autogen.sh
./configure
```

### 4.2 切换版本编译（务必清理旧 `.lo`/`.o`）

Automake 在预处理 `.S` 文件时会自动传入 `CPPFLAGS`（使用 `CPPFLAGS` 不会覆盖 `configure` 生成的默认 `CCASFLAGS`）。由于仅变更命令行宏不会更新 `.S` 文件时间戳，**每次切换宏值前必须先删除旧的目标文件**，否则 `make` 会跳过重编。

**编译指令融合版（`FUSION=1`）：**

```bash
rm -f crc/aarch64/crc32_iscsi_neon_eor3.lo crc/aarch64/crc32_iscsi_neon_eor3.o
make -j$(sysctl -n hw.ncpu) CPPFLAGS="-DCRC32C_NEON_PMULL_EOR_FUSION=1"
```

**编译不融合优化版（`FUSION=0`）：**

```bash
rm -f crc/aarch64/crc32_iscsi_neon_eor3.lo crc/aarch64/crc32_iscsi_neon_eor3.o
make -j$(sysctl -n hw.ncpu) CPPFLAGS="-DCRC32C_NEON_PMULL_EOR_FUSION=0"
```

### 4.3 反汇编确认编译产物

在运行基准前，建议用 `otool` 快速确认当前目标文件中实际编入的指令序列：

```bash
otool -tv crc/aarch64/.libs/crc32_iscsi_neon_eor3.o | grep -E 'pmull|eor' | head -n 40
```

- **融合版（`FUSION=1`）**：应看到成对紧邻的 `pmull2` + `eor`（4 组）与 `pmull` + `eor`（4 组），且无 `eor3`、无 `str d8`。
- **不融合版（`FUSION=0`）**：应看到按 lane 排列的 `pmull2`、`pmull`、`eor3` 三连组，且无 `str d8`。

### 4.4 正确性验证

两个版本切换编译后，均应运行 ISA-L CRC 单元测试（覆盖短包 `<128 B`、刚好 `128 B`、非对齐长度及多轮大块边界）：

```bash
make check TESTS="crc/crc_base_aliases_test crc/crc32_iscsi_test"
# 或者直接编译并运行单个测试程序（视仓库中测试 target 名称而定）：
make crc/crc32_iscsi_test && ./crc/crc32_iscsi_test
```

### 4.5 性能基准测试

编译并运行 CRC32C 性能测试程序（默认构建目标通常为 `crc/crc32_iscsi_perf`，具体名称以仓库 `Makefile.am` 为准）：

```bash
make crc/crc32_iscsi_perf
./crc/crc32_iscsi_perf
```

为获得 Apple M5 上稳定、可复现的 A/B 数据，建议按以下方式执行：

1. **电源与核心绑定**：插电运行并关闭后台高负载程序；在 macOS 上可通过 QoS/性能核调度（避免落入能效核）确保主线程运行在 M5 的 P-core / Super core 上。
2. **交替采样（ABBA 顺序）**：按 `融合版 → 不融合版 → 不融合版 → 融合版` 交替编译或运行多轮，取中位数（median）和分布区间，抵消睿频与温控波动。
3. **重点记录的数据块档位**：
   - **L1 命中区**：`1 KiB`、`4 KiB`、`8 KiB`、`16 KiB`、`32 KiB`（最直接反映 `PMULL+EOR` 融合降低 μop 发射压力的收益）。
   - **L2 / 内存带宽区**：`64 KiB`、`256 KiB`、`1 MiB`、`8 MiB`（观察是否触及访存瓶颈以及 8 条 `prfm` 的影响）。

## 5. 进阶：单进程同台交替对比（可选）

如果希望避免反复 `make` 并在同一进程内做严格交替热身测试，可以在 `crc/aarch64/` 下新增两个 3 行包装文件并加入 `lsrc_aarch64`，无需改动主 `.S` 文件：

**`crc/aarch64/crc32_iscsi_neon_fused.S`：**

```asm
#define CRC32C_NEON_PMULL_EOR_FUSION 1
#define CRC32C_NEON_FUNC_NAME crc32_iscsi_neon_fused
#include "crc32_iscsi_neon_eor3.S"
```

**`crc/aarch64/crc32_iscsi_neon_eor3_opt.S`：**

```asm
#define CRC32C_NEON_PMULL_EOR_FUSION 0
#define CRC32C_NEON_FUNC_NAME crc32_iscsi_neon_eor3_opt
#include "crc32_iscsi_neon_eor3.S"
```

在基准代码中声明这两个 `extern uint32_t` 函数指针，即可在同一轮测试中直接对 `crc32_iscsi_neon_fused`、`crc32_iscsi_neon_eor3_opt` 与原始基线做配对对比。
