# YYSLS Storage Router

一个面向 Windows 10/11 的《燕云十六声》跨 NTFS 分区存储工具。它把若干完整的官方 `.mpk` 容器复制到另一块 NTFS 卷，完成 SHA-256 校验后，在原路径创建文件符号链接。启动器和游戏仍访问原来的文件名，实际字节由扩展卷承载。

## 它解决什么问题

官方 PC 启动器支持分包下载，但当前仍要求一个安装目录。两个分区的剩余空间合计足够、任一分区单独不足时，本工具可以迁出一部分已完成资源，给原安装分区腾出空间。

逻辑资源包与磁盘文件并非一一对应。例如“青州 3.5G”会与其他资源混合写入多个 `Patch*.mpk` 容器。本工具只迁移完整容器，不解包、不修改容器、不篡改官方清单，也不会宣称迁出的某个容器只属于某张地图。

## 风险边界

- 工具只使用 Windows NTFS 文件符号链接，不注入进程、不读取内存、不改网络流量、不改游戏内容。
- 微软文档说明，普通文件打开操作会跟随符号链接访问目标；删除链接只删除链接本身。部分应用可显式选择把重解析点当作链接对象处理，因此无法仅凭 Windows 机制保证所有未来启动器版本兼容。
- 《燕云十六声》官方公平运营公告打击破坏公平性的第三方辅助软件，但官方公开文档没有对游戏资源符号链接作出书面许可。任何第三方都无法替官方承诺“绝不会封号”。保守用户应先向官方客服取得书面确认。
- 建议第一次只迁移约 3.5–4 GiB，执行启动器资源校验并进入对应场景测试。遇到异常先退出启动器，再运行恢复。

## 安全设计

- 默认只分析或预演，真实迁移必须同时提供 `-Execute -AcceptCompatibilityRisk`。
- 拒绝在游戏或启动器仍运行时操作。
- 只选择根资源目录中大于 64 MiB、名称符合 `Patch数字.mpk` 的普通文件。
- 每个文件先复制到目标卷，再对源和目标计算 SHA-256。
- 原文件临时改名后创建链接；链接创建失败时自动把原文件改回。
- 每个步骤写入独立安装清单，支持完整校验和恢复。
- 不修改 `Patch.mpkdb`、分包清单、启动器、DLL、EXE、反作弊文件或锁文件。

## 快速开始

先正常退出游戏和官方启动器。双击 `Start-GUI.cmd` 打开“燕云资源分盘助手”；程序会尽量自动识别游戏目录和另一块 NTFS 卷，也可以在窗口顶部手动选择：

1. 左侧选择“青州”“止戈”等官方逻辑包。包名只是“当时为谁腾空间”的批次标签，不表示右侧容器归这个包独占。
2. 右侧检查将要移动的完整 `Patch*.mpk` 共享容器、源路径和目标路径。
3. 点击主按钮。已下载包显示“一键迁移并校验”；未下载包会根据源卷缺口显示“直接官方下载”或“腾出缺口并下载”。
4. 某个批次已有扩展盘映射时，该行会显示“释放 E”。点击后，工具把共享容器校验并搬回游戏盘，随后删除 E 盘副本和映射关系。
5. 完整校验、断链修复、接受官方更新等低频功能统一放在“工具与恢复”菜单中。

对尚未下载的逻辑包，工具使用保守公式 `所需腾出 = max(0, 包体大小 + 2 GiB 缓冲 - 源卷当前可用空间)`。空间已经足够时不迁移任何文件，只保存基线并打开官方启动器；空间不足时只迁出覆盖缺口所需的完整容器。用户仍需在官方界面确认下载。下载完成并关闭启动器后，在“工具与恢复”中接受官方更新，工具会先做完整 SHA-256 一致性检查，通过后才更新可信基线并保留旧哈希历史。

所有后台操作均可点击“停止当前操作”。复制和哈希按数据块响应取消，文件替换与链接切换只在单文件事务边界停止。已有映射后重新选择扩展存储位置，会进入目录切换流程：逐文件复制、校验、切换链接，再删除旧实体；同卷切换只需要容纳一个最大容器的临时空间。

GUI 会请求管理员权限；拒绝 UAC 后仍可用命令行做只读分析。`Start.cmd` 提供传统菜单，`Start-Admin.cmd` 提供管理员菜单。

命令行方式更适合审计：

```powershell
# 1. 只读分析
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Analyze `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\yysls_extend\YYSLS-Storage-Router-data'

# 2. 预演迁移 3.5 GiB，不改文件
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Migrate -MoveGiB 3.5 `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\yysls_extend\YYSLS-Storage-Router-data'

# 3. 执行迁移
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Migrate -MoveGiB 3.5 -Execute -AcceptCompatibilityRisk `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\yysls_extend\YYSLS-Storage-Router-data'

# 4. 完整 SHA-256 校验
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Verify `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\yysls_extend\YYSLS-Storage-Router-data'

# 5. 恢复预演与执行
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Restore `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\yysls_extend\YYSLS-Storage-Router-data'

powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Restore -Execute `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\yysls_extend\YYSLS-Storage-Router-data'

# 6. 预演切换扩展存储目录
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action RelocateStore `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\yysls_extend\YYSLS-Storage-Router-data' `
  -NewStoreRoot 'E:\another-folder\YYSLS-Storage-Router-data'
```

创建文件符号链接通常需要管理员权限；Windows 开发者模式开启时可以非管理员创建。权限不足时工具会在删除任何原文件前自动复原并停止。

## 更新后的行为

官方启动器若以普通文件写入方式更新已路由的 `.mpk`，写入会落到扩展卷。若启动器通过“新文件替换旧文件”的方式更新，原符号链接可能被替换为 D 盘普通文件。更新后运行 `Verify`：工具会报告链接是否仍存在。目标卷中的旧容器不会被自动删除，避免误删数据。

官方更新可能合法改变已路由容器的长度和哈希。默认 `Verify` 会把这种变化标为需要确认，不会擅自覆盖旧基线。确认官方更新已完成、游戏与启动器均已退出后，可以显式接受新基线，同时保留旧版本审计记录：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Verify -Execute -AcceptOfficialUpdates `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\yysls_extend\YYSLS-Storage-Router-data'
```

“把尚未下载的逻辑包全部直接写到扩展卷”没有开放：实测证明官方补丁器把一个逻辑包分散写入全部主容器，且空间预检仍读取游戏目录所在卷。当前工作流只在源卷无法容纳“包体 + 2 GiB 缓冲”时迁移空间缺口，再由官方启动器补充下载；已路由容器中的那部分新增字节会跟随链接进入扩展卷。

仓库内的只读 [`download-probe.ps1`](./download-probe.ps1) 可以保存下载前基线并比较下载结果，不会修改官方配置或资源。实验步骤和字段解释见 [`docs/DOWNLOAD-EXPERIMENT.md`](./docs/DOWNLOAD-EXPERIMENT.md)。

## 官方卸载、实际占盘与释放 E

官方逻辑包卸载与本工具的腾挪批次彼此独立。以“止戈”为例，官方删除的是 `Patch.mpkdb` 与补丁清单中归属止戈的逻辑条目；本工具标为 `pvp` 的 7 个文件，只是下载前为了给 D 盘腾空间而随机选出的完整共享容器。它们原本就含有核心资源和其他包内容，止戈下载也同时写入了其余数百个容器。因此不能把“止戈标签”解释为“这 7 个文件可随止戈整包删除”。

当前实测中，官方启动器确实识别了止戈卸载：日志记录约 2.70 GiB 逻辑条目进入删除列表，但同一次运行只压实了一个垃圾比例达到阈值的容器，实际物理压实约 25.89 MiB。其余已失效区段留在共享容器内部，供补丁器后续复用；文件长度和磁盘可用空间不会立即按 4.1 GiB 同步变化。这个行为来自当前启动器 `1.9.65` 的本机实验，不应外推为所有版本都固定如此。详细证据见 [`docs/STORAGE-RECLAIM.md`](./docs/STORAGE-RECLAIM.md)。

左侧逻辑包行的“释放 E”解决的是扩展盘占用：工具读取目标实体的当前实际大小，确认 D 盘有足够空间，逐文件复制回 D 盘并比较双端 SHA-256，再把符号链接替换为普通文件，最后删除 E 盘副本。它会让 E 盘增加约等量可用空间、D 盘减少约等量可用空间，整机总占用基本不变。若目标是减少整机总占用，应继续使用官方分包删除与官方压实逻辑；项目不会自行重写 `Patch.mpkdb` 或拆改共享 `.mpk`。

## 断链、重复副本与恢复

官方删除分包后建议运行 `router.ps1 -Action Audit`，或在 GUI 的“工具与恢复”中检查全部映射环境。Windows 的标准 `DeleteFile` 行为是删除符号链接本身而保留目标，因此启动器采用不同删除路径时可能留下 E 盘孤儿文件。`Reconcile` 提供默认只预演的故障协调；菜单中的“修复选中批次的断链或重复副本”会执行相同规则：只自动处理断链、过期清单状态，以及经过 SHA-256 证明与 D 盘文件完全相同的 E 盘重复副本。健康映射不会被该命令清空，请直接点击相应逻辑包行的“释放 E”。完整状态表与恢复命令见 [`docs/LIFECYCLE.md`](./docs/LIFECYCLE.md)。

## 项目状态

当前版本是面向真实安装结构验证的早期版本。首次迁移后请在 Issue 中附上以下非隐私信息：Windows 版本、官方启动器版本、迁移文件数、`Verify` 结果、启动器资源校验结果。不要上传账号、UDID、完整启动器日志或游戏目录截图中的个人信息。

录制介绍视频、讲解实现原理或移植思路时，可直接使用 [`docs/VIDEO-GUIDE.md`](./docs/VIDEO-GUIDE.md) 中的流程、口播要点和跨游戏类比。

## 依据与延伸阅读

- [微软：mklink 命令](https://learn.microsoft.com/windows-server/administration/windows-commands/mklink)
- [微软：创建符号链接](https://learn.microsoft.com/windows/win32/fileio/creating-symbolic-links)
- [微软：符号链接对文件系统函数的影响](https://learn.microsoft.com/windows/win32/fileio/symbolic-link-effects-on-file-systems-functions)
- [《燕云十六声》PC 安装指引与配置说明](https://www.yysls.cn/news/update/20241225/40412_1200141.html)
- [《燕云十六声》公平运营公告](https://www.yysls.cn/news/update/20241225/40412_1157210.html)
- [官方关于 PC 分包下载功能的说明](https://www.yysls.cn/news/official/20260612/37780_1304101.html)

## 许可

MIT。项目与网易或《燕云十六声》官方无隶属或背书关系。
