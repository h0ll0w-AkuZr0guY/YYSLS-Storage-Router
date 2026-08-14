# 映射、官方卸载与残留处理

## 为什么需要单独检查

官方说明称分包资源支持按需清理并释放硬盘空间。对普通文件，这由官方补丁器独立完成；对已映射文件，Windows API 的具体语义会产生两个分支：

- 通过普通文件句柄改写、截断或压缩时，操作会跟随链接落到 E 盘目标；
- 通过 `DeleteFile` 删除符号链接路径时，Windows 删除链接本身，不会删除 E 盘目标。

第二种情况可能留下“D 盘入口消失、E 盘目标仍占空间”的孤儿文件，因此不能只看官方界面显示的已释放容量。

## 状态模型

`router.ps1 -Action Audit` 会把每条映射归入以下状态：

- `Healthy`：D 盘链接、指向关系和 E 盘目标都完整；
- `BrokenLink`：链接仍在但 E 盘目标已消失；
- `SourceMissingTargetPresent`：D 盘入口消失，E 盘留下孤儿目标；
- `RegularSourceTargetPresent`：启动器已在 D 盘创建普通文件，E 盘旧目标仍在；
- `RegularSourceOnly`：映射已经实质恢复到 D 盘，但清单仍标记为 Routed；
- `BothMissing`：两端资源都不存在；
- `MisdirectedLink`：链接指向与清单不一致，必须人工处理。

## 安全协调

先预演：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Reconcile -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\yysls_extend\YYSLS-Storage-Router-data'
```

确认计划后执行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Reconcile -Execute -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\yysls_extend\YYSLS-Storage-Router-data'
```

自动协调严格限定为：清理断链、修正已无文件的清单状态，以及在 D/E 文件 SHA-256 完全相同时删除 E 盘重复副本。内容不同的两份文件不会被自动删除。

全部载荷清理完成后，空的 `Patch` 载荷目录会被移除；体积很小的 `.yysls-router/manifest.json` 会继续保留，作为恢复和历史审计依据。该 JSON 文件不是重解析点，不会影响 Windows 路径解析或后续官方下载。

若 D 盘入口消失但 E 盘目标仍在，默认只报告。确认要保留 E 盘内容时，可以显式添加 `-RepairMissingLinks` 重建链接；通常需要管理员权限或 Windows 开发者模式。确认官方已经卸载对应内容、确实要删除孤儿文件时，目前仍要求人工确认和处理，工具不会把逻辑包标签误当成物理文件所有权。

## 正常撤销映射

资源仍然需要保留时使用 `Restore`。工具先把 E 盘目标复制回 D 盘临时文件，比较 SHA-256，随后删除链接、原子替换为普通文件，再删除 E 盘目标并把清单标记为 `Restored`。源卷空间不足时会在复制前停止。

GUI 中的“映射环境检查”会审计整套安装；选择具体逻辑包后，“保守协调残留”执行该包的保守协调规则。孤儿目标、内容冲突和错误指向只会写入日志并等待人工处理，不会被按钮自动删除。

## 依据

- [《燕云十六声》官方：PC 端分包资源支持按需清理](https://www.yysls.cn/news/official/20260612/37780_1304101.html)
- [Microsoft：符号链接对文件系统函数的影响](https://learn.microsoft.com/windows/win32/fileio/symbolic-link-effects-on-file-systems-functions)
