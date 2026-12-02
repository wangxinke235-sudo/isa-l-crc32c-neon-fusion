# ISA-L NEON CRC32C A/B 测试

在苹果 M5 上比较同一个 NEON CRC32C 函数的两种指令顺序。主循环每轮处理 64 字节。

| 版本 | 开关 | 指令怎么排 |
|---|---:|---|
| A 原版 | `0` | 先算四路 `PMULL`，再逐路做 `EOR`。 |
| B 融合候选版 | `1` | 每路 `PMULL` 后紧跟对应的 `EOR`，每轮有四对融合候选。 |

## 改了什么

三个文件都在 `crc/aarch64/` 下。

- `crc_common_pmull.h` 写入 A、B 两套主循环。B 版让 `EOR` 紧接 `PMULL`，读写同一个结果寄存器。
- `crc32_refl_common_pmull.h` 把 A/B 开关传给主循环。
- `crc32_iscsi_refl_pmull.S` 定义编译开关 `ISAL_CRC32C_NEON_PMULL_EOR_FUSION`，默认选 A 版。

两个 `.h` 里的九条 `movk` 给常量和移位量加了 `#`，让 Clang 能正确解析。这是汇编写法调整。

## 编译和运行

在放好三个修改文件的 ISA-L 仓库根目录执行。使用原版 `crc32_iscsi_perf.c`，由 `-Dcrc32_iscsi=crc32_iscsi_refl_pmull` 让本次测试直接调用 NEON 函数。

```bash
for isal_fusion in 0 1; do
    xcrun clang -arch arm64 -O3 -Iinclude \
        -Dcrc32_iscsi=crc32_iscsi_refl_pmull \
        -DISAL_CRC32C_NEON_PMULL_EOR_FUSION="$isal_fusion" \
        crc/crc32_iscsi_perf.c crc/aarch64/crc32_iscsi_refl_pmull.S \
        -o "crc32_iscsi_perf_neon_$isal_fusion"
done
```

在支持 PMULL 的 AArch64 Linux 上做功能检查时，可以把 `xcrun clang -arch arm64` 换成 `gcc`。

生成两个程序后，分别运行。

```bash
./crc32_iscsi_perf_neon_0
./crc32_iscsi_perf_neon_1
```

## 怎么看结果

1. 先看两版的 `finish 0x...`，CRC 值应一致。
2. 默认测的是 **8 KiB warm**。A、B 交替各跑 3～5 次，比较吞吐量 `MB/s` 的中位数。

两版已通过 AArch64 Linux 和 macOS ARM64 交叉汇编，反汇编也确认了 B 版的四组配对。M5 真机上的实际融合情况和性能收益待测。
