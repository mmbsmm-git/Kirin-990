# baseline（可选输入）

三者任给其一，脚本按优先级选用：

1. **workflow 输入 `BOOT_IMG_URL`**（推荐，不用往仓库塞大文件）
2. `baseline/boot_orig.img`（单文件 < 100MB 可直接放）
3. `baseline/tas.config`（已经手工导出好的 config 文本）

有 boot 镜像时，CI 用内核树自带的 `scripts/extract-ikconfig` 离线抠出
`CONFIG_IKCONFIG` 数据块（兜底：直接找 `IKCFG_ST` 后的 gzip 流），
生成真机运行内核的 config，再 `olddefconfig` 编译，并与
`merge_kirin990_defconfig` 出 `config_diff.txt` 差异报告。

> HarmonyOS 对 app 域收紧了整个 procfs，`/proc/version`、
> `/proc/config.gz` 都 Permission denied；但 `config.gz` 节点存在
> 即说明 `CONFIG_IKCONFIG=y`，所以离线抠取不需要 root / adb / Shizuku。

都没有时，回退内置 `merge_kirin990_defconfig`，行为与旧版一致。
