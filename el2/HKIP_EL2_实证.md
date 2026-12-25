# TAS-AN00 本机 HKIP / HVC 实证（离线，从 boot.img 反汇编）

数据来源：用户提供的当前运行 boot.img（Android bootimg v2，30MB）→ gzip 内核解压得 `Image`（73,217,300 字节）→ 恢复内嵌 kallsyms（206,418 行）。`_text = 0xffffffc010000000`，Image 头 `text_offset=0`，故**文件偏移 = 符号虚拟地址 − 0xffffffc010000000**（线性映射，已用 Image 头与符号范围校验）。

复现：`python3 dis_hkip.py`（需 capstone），完整反汇编留档见 `hkip_disasm.txt`。

## 1. 调用链与导出符号

| 符号 | VA |
|---|---|
| `hkip_hvc4` / `hkip_hvc3` / `hkip_hvc2` / `hkip_hvc` | `0xffffffc01000dbe0`（同址别名） |
| `hkip_hvc_dispatch` | `0xffffffc01204ac18` |
| `__arm_smccc_hvc` | `0xffffffc010003e2c` |
| `hkip_update_xid_root` | `0xffffffc01204ae0c` |
| `hkip_check_xid_root` | `0xffffffc01204afbc` |
| `hkip_check_uid_root` | `0xffffffc01204b0ec` |
| `hkip_check_gid_root` | `0xffffffc01204b18c` |
| `hkip_hhee_probe` | `0xffffffc01204a548` |

`hkip_hvc4` 本体只有三条指令：

```
0000dbe0  b    #0xffffffc01204ac18     ; → hkip_hvc_dispatch
0000dbe4  ret
0000dbe8  hvc  #0
```

即它是**导出给模块/内核其他代码用的跳板**，真正逻辑全在 `hkip_hvc_dispatch`。

## 2. 完整寄存器约定（报告里"无法离线确定"的那块，本机实证）

`hkip_hvc_dispatch` 开头读 feature flag `[0xffffffc0142af000 + 0x698]` 的 bit0：

- **flag=0（真 HVC 路径）**：`mov x7, xzr` → `bl __arm_smccc_hvc`，返回后 `ldur w0, [x29,#-0x28]` 取结果。标准 SMCCC：`x0` = function id，`x1..x6` = 参数，`x7` = client id = 0，由 `__arm_smccc_hvc` 执行 `hvc #0`。
- **flag=1（EL1 模拟路径）**：只接受 `x0 == 0xC6001050`，不匹配就 `mov w0, #0x20c` 返回错误；否则在 EL1 自己算位、自己写，不真发 HVC。

`0xC6001050` = ROWM_SET_BIT，调用现场（`hkip_update_xid_root` 0x204aea8）：

```
adrp  x1, #0xffffffc0142b0000    ; x1 = 位图页 VA
mov   w0, #0x1050
mov   w3, w8                     ; x3 = 要写的值 0/1
add   x1, x1, #0
movk  w0, #0xc600, lsl #16       ; x0 = 0xC6001050
bl    hkip_hvc4                   ; x2 此时 = 从 sp_el0+0x640 取的 tid
cbnz  w0, brk #0x800             ; HVC 返回非零 → 复位
```

dispatch 内的算法：

```
and x11, x2, #7        ; bit  = tid & 7
lsr x8,  x2, #3        ; byte = tid >> 3
lsl w10, w10, w11      ; mask = 1 << bit
cbz x3  → ldrb w11,[x1,x8]; bic w10,w11,w10   (清位)
else    → ldrb w11,[x1,x8]; orr w10,w11,w10   (置位)
strb w10, [x1, x8]     ; 写回位图页
```

**结论：`hkip_hvc4(fid=0xC6001050, x1=位图页VA, x2=tid, x3=0/1)`，其余寄存器未参与。** 这与"EL1 直写被静默丢弃、必须走内核 HVC"的说法一致，只是本机在 flag 置位时由 dispatch 在 EL1 代劳。

## 3. 位图页、tid 来源、上限

- 两张位图页：`0xffffffc0142b0000`（uid/xid 系）与 `0xffffffc0142b1000`（gid/xid2 系），每页 `0x1000`，由 `0xC6001040` 在启动期注册（现场 `0x313c81c` / `0x313c83c`：`x1=页VA, x2=0x1000`）。
- tid 来源：`mrs x8/x20, sp_el0` → `ldrsw x2, [x8, #0x640]`。即 `task_struct + 1600 (0x640)` 的 u32 pid 缓存，与 `TASK_HKIP_XID_OFF=1600` 一致。
- `[x8, #0x800]` 同一批代码里被当 cred 指针读（如 `hkip_check_xid_root` 0x204aff8 起），即 **`task_struct.cred = 2048`** —— 与 `profile/offsets-5.10.43.final-v2.conf` 里 `cred=2048`、`pid=1600` 精确吻合，等于对那份几何做了一次独立校验。
- 上限：`ubfx x10, x9, #0xf, #0x11; cbnz w10, ...` 与 `cmp w2, #8, lsl #12` → **tid < 0x8000 (32768)** 才查位；越界时跳过位图检查（走 cred 检查分支）。
- 失败形态：位图不符或 HVC 返回非零 → `brk #0x800`（`hkip_check_*` 里还先 `bl printk` 再 brk），即整机复位。这就是"设备莫名重启"的来源。

## 4. 本机没出现 0xC6001054，替代是 0xC6001051

对整份 Image 做 4 字节对齐扫描，`movk w0, #0xc600, lsl #16` 共 65 处，**没有任何一处把低半字构造成 0x1054**。同代工程说的 `ROWM_WRITE_8 (0xC6001054)` 不是这颗内核的号。

本机大量出现的是 **`0xC6001051`**（至少 20 处），现场形态统一：

```
mov  w0, #0x1051
mov  x2, sp            ; 或 add x2, sp, #8  → 源缓冲
movk w0, #0xc600, lsl #16
mov  w3, #8            ; 长度：4 / 8 / 0x30 / 0x250 都出现过
mov  x1, <目标 VA>
bl   hkip_hvc4
```

即 `x1=目标地址, x2=源缓冲, x3=长度`，是**写受保护内存（ROWM/RO 页）的通用入口**。对"伪造 policydb / permissive_map"或"一次性写 0xff 覆盖 8 个 tid"来说，这比按位 SET_BIT 更直接。另一常见号 `0xC6001057`（x1=某结构，x2=任务/地址）与 `0xC6001040/0x1042/0x1043` 属注册/页保护类。

⚠️ 边界：以上是**调用点形态**的实证，EL2 侧对各 fid 的参数语义、是否允许从当前上下文调用，镜像里看不到，仍需真机验证；不要照抄同代工程的 0x1054 参数布局。

## 5. `hkip_update_xid_root` 的判定顺序（写位图的时机）

```
x0=cred* → 取 [cred+4]/[+0x14]/[+0xc] 判 uid/suid/euid 等
        → 判 [cred+0x28]/[+0x30] 得 w8 = 是否"root 态"
mrs x20, sp_el0; ldrsw x2,[x20,#0x640]   ; tid
cbz w2 → 跳过（pid=0 窗口，万能短路）
cmp w2, #8,lsl #12 → 越界处理
读 [位图页 + tid>>3] 的 bit
cmp w8, w9 → 不等才发 0xC6001050 更新
cbnz w0 → brk #0x800
后半段对第二张页 (0xffffffc0142b1000) 重复同一套
```

`pid=0` 短路（清零 `[task+0x640]`）在这颗内核上确实存在且被多处使用，但用完必须还原，否则 pid=0 任务长驻同样触发 `brk`。

## 6. 对路线的影响

- 报告"hvc3 完整参数约定未知"这条风险，对 `0xC6001050` 已在**本机镜像**层面闭合；对 policydb 伪造那条，本机给出的是 `0xC6001051` 形态而非 0x1054，同代工程参数不可直接套。
- `CONFIG_MODULE_SIG_FORCE=y` + HKIP 只认华为签名 → 别再投入自编 ko；`hkip_hvc4` 是**已导出符号**（`__ksymtab_hkip_hvc4` 在表里），它的存在说明"借用内核自身 HVC"这条设计在本机成立，但前提仍是先有内核任意读写。
- 这些全是离线结论，不改变当前卡点：GhostLock 的 one-shot route 不命中（见 `状态与下一步.md`）。
