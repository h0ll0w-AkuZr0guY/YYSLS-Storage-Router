# 官方补充下载兼容性实验

## 目的

验证官方启动器下载尚未安装的逻辑包时：

1. 是否通过现有文件符号链接继续写入扩展卷；
2. 是否会用新普通文件替换链接；
3. 源卷空间预检使用哪个卷；
4. 新增字节分别有多少落到源卷和扩展卷。

## 已知事实

- 官方日志会为每个逻辑包执行 `StageLauncherDownload:_check_fenbao_space`，其中 `available` 来自游戏目录所在卷。
- 逻辑包会拆成大量条目写入共享 `Patch*.mpk`，不是一个逻辑包对应一个文件。当前安装有 300 个承担绝大多数容量的主容器，另有一批高编号小容器。
- 当前 `sub_patchlist_mid_pvp.txt` 记录的“止戈”资源有 52,931 个条目；文件正文使用官方 `HEXB_` 编码。
- 本项目不会解密私有清单、模拟私有下载协议、修改 `patch_conf.json`、改写 `Patch.mpkdb`，也不会自动操作账号或反作弊组件。

因此，“把某个包的全部新增字节强制定向到另一卷”不能先验保证。可验证的安全路线是迁出现有完整容器以释放源卷空间，再让官方补丁器继续工作，并记录它是否跟随链接。

## 操作步骤

先保存基线：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\download-probe.ps1 `
  -Action Snapshot -Package pvp -GameRoot 'D:\yysls'
```

仅在官方启动器中选择“止戈”并完成或暂停下载。随后比较：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\download-probe.ps1 `
  -Action Compare -Package pvp -GameRoot 'D:\yysls' `
  -ReportPath '.\.local\download-probe-pvp-report.json'
```

关键字段：

- `ChangedRoutedBytes`：写入已有链接并实际落到扩展卷的净增字节；
- `ChangedLocalBytes`：写入源卷普通容器的净增字节；
- `LostLinkCount`：被启动器替换掉的链接数；
- `GameFreeBytesDelta`：游戏所在卷可用空间变化；
- `AfterPackageState`：官方 `patch_conf.json` 报告的下载状态。

实验结束后还要运行 `router.ps1 -Action Verify` 做完整 SHA-256 与重解析点校验。只有链接保留、官方校验通过、游戏可进入，才能把该启动器版本记为“实验兼容”。这仍不等于官方书面许可或永久兼容承诺。

## 2026-08-14 止戈实测结果

环境：官方启动器 `1.9.65`，中等资源档，下载前已把 6 个主容器映射到 E 盘。

- 官方空间预检：`needed=3215735.5927734KB`，`available=30765688KB`；可用空间来自游戏所在的 D 盘。
- 官方清单：52,931 个止戈条目，其中 44,759 个需要获取。
- 下载完成后，300 个主 `Patch*.mpk` 容器全部发生变化。
- 6 个已映射容器全部保留链接，共新增 76,113,437 字节，实际写入 E 盘。
- 294 个普通主容器共新增 2,890,932,947 字节，写入 D 盘。
- `LostLinkCount=0`；D 原路径和 E 目标路径的逐文件 SHA-256 全部一致。
- `patch_conf.json` 最终把 `pvp` 加入 `pkg_name_list`，并清空 `downloading_list`。

结论：当前启动器版本会跟随文件符号链接更新目标，基本兼容本项目的映射方式；逻辑包同时横跨全部主容器。只迁移少量主容器时，只有落入这些容器的那部分新增字节进入 E。若要求某个逻辑包 100% 写入 E，就必须预先映射全部主容器，约占当前 151 GiB，失去分盘意义。

后续通过官方界面卸载止戈时，补丁日志把约 2.70 GiB 条目标记为删除，但同一轮只实际压实约 25.89 MiB。映射的 7 个容器仍包含其他逻辑包的有效条目，不能按 `pvp` 标签整文件删除。卸载证据、三种空间口径与 0.5.0 的“释放 E”流程见 [`STORAGE-RECLAIM.md`](./STORAGE-RECLAIM.md)。

项目因此采用“官方下载准备”而非伪造“整包直写”：先检查 D 盘是否已经能容纳“官方包体 + 2 GiB 缓冲”；足够时不迁移，存在缺口时才迁出覆盖缺口所需的完整容器。随后保存基线并打开官方启动器。资源选择、网络请求、索引更新和删除仍全部交给官方补丁器。

下载或官方修复完成后，先完全退出启动器，再在 GUI 中选择相应逻辑包并点击“接受官方更新”。该操作会调用完整校验流程：源路径必须仍为指向清单目标的符号链接，且源、目标 SHA-256 必须一致；随后才更新当前哈希，旧值写入 `VersionHistory`，便于审计和恢复判断。
