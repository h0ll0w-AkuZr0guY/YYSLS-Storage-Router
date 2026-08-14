# 燕云资源分盘助手

> 一块盘装不下，两块盘合起来明明还有空间。让《燕云十六声》继续使用原安装目录，把一部分真实数据安全放到另一块 NTFS 分区。

[![Release](https://img.shields.io/github/v/release/h0ll0w-AkuZr0guY/YYSLS-Storage-Router?display_name=tag&sort=semver)](https://github.com/h0ll0w-AkuZr0guY/YYSLS-Storage-Router/releases/latest)
![Windows 10/11](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4?logo=windows)
![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell)
[![MIT License](https://img.shields.io/badge/License-MIT-2E8B57.svg)](./LICENSE)

![燕云资源分盘助手主界面](./docs/images/gui-overview.png)

## 你可能正卡在这个场景

游戏完整资源接近 180 GiB。D 盘还有 25 GiB，E 盘还有 20 GiB，合起来明明够装下一批新资源，官方启动器却只能认一个安装目录。

燕云资源分盘助手做的事情很像“仓库换址”：

- 启动器和游戏仍去 D 盘原地址找 `Patch64.mpk`；
- 工具把完整容器搬进 E 盘，在原地址留下 Windows 文件符号链接；
- 游戏沿着链接找到真实文件，不需要知道仓库已经换了位置；
- 想撤销时，点击【释放 E】，工具会校验并把容器安全搬回 D 盘。

```mermaid
flowchart LR
    A["官方启动器 / 游戏"] --> B["D:\\...\\Patch64.mpk<br/>原路径不变"]
    B --> C["NTFS 文件符号链接"]
    C --> D["E:\\...\\Patch64.mpk<br/>真实字节"]
```

项目不注入进程，不修改游戏逻辑，不改封包内容，也不伪造官方资源索引。它只管理完整 `Patch*.mpk` 容器在两个 NTFS 卷之间的物理位置。

## 三步开始

1. 从 [Releases](https://github.com/h0ll0w-AkuZr0guY/YYSLS-Storage-Router/releases/latest) 下载最新 ZIP，解压到任意普通文件夹。
2. 完全退出游戏和官方启动器，双击 `Start-GUI.cmd`，接受 Windows 管理员权限提示。
3. 选择游戏目录和扩展存储目录，在左侧点一个逻辑包，确认右侧计划后点击主按钮。

首次使用建议只迁移约 3.5～4 GiB，完成官方资源校验并实际进入对应地图或玩法。项目已在真实安装中验证青州、止戈和侠境映射；止戈曾完成游戏内游玩验证。

## 界面会替你做决定

### 空间够：什么也不搬，直接交给官方

如果 D 盘已经能容纳“待下载包体 + 2 GiB 缓冲”，工具不会为了看起来忙碌而迁移文件，只保存下载基线并打开官方启动器。

### 空间不够：只搬刚好覆盖缺口的完整容器

![空间缺口下载规划](./docs/images/gui-download-plan.png)

计算公式很朴素：

```text
需要腾出的空间 = max(0, 包体大小 + 2 GiB 缓冲 - D 盘当前可用空间)
```

例如待下载资源需要 18.82 GiB，而 D 盘只剩 5 GiB，工具会规划覆盖缺口所需的完整共享容器。迁移和校验完成后，仍由官方启动器下载资源。

### 改主意了：一键释放扩展盘

左侧已有腾挪批次的行会出现【释放 E】。点击后，工具把这些共享容器逐个搬回游戏盘、比较 SHA-256、恢复普通文件，再删除扩展盘副本。

这会让 E 盘增加约等量可用空间，D 盘减少约等量可用空间。它清空的是映射环境，不会把“青州”“止戈”等标签误当成文件所有权，更不会顺手删掉混在同一容器里的公共资源。

## 为什么包名旁边写着“共享容器”

“青州 3.53 GiB”“止戈 4.08 GiB”是玩家看到的逻辑包；磁盘上的 `Patch64.mpk`、`Patch170.mpk` 是物理容器。两者更像“购物清单”和“货车”：

- 一张购物清单上的东西会分散装进许多货车；
- 一辆货车也会同时装着多张清单里的东西；
- 因此不能因为一辆货车是在下载止戈前迁走的，就断言整辆车只属于止戈。

实测止戈的 52,931 个逻辑条目横跨全部 300 个主容器。项目只迁移完整容器，不拆包，不重写 `Patch.mpkdb`。这牺牲了一点“按包精确分盘”的想象空间，换来更清楚、可审计的安全边界。

## 每个文件都是一笔小事务

真实迁移不是“先剪切，再祈祷”。每个容器都会依次经历：

1. 复制到扩展卷临时位置；
2. 对源文件和目标文件计算完整 SHA-256；
3. 哈希一致后暂存原文件；
4. 在原路径创建指向目标的文件符号链接；
5. 验证链接可以读取且指向正确目标；
6. 写入独立安装清单，进入下一个容器。

链接创建失败时，原文件会立即复原。复制和哈希可以随时请求停止；路径交换只会停在单文件事务边界，不会故意把用户留在“源文件已走、链接还没建好”的半截状态。

![可安全停止的后台操作](./docs/images/gui-safe-cancel.png)

## 它会做什么，也明确不做什么

| 会做 | 不会做 |
| --- | --- |
| 跨 NTFS 卷迁移完整 `Patch数字.mpk` | 注入游戏、读取内存或修改网络流量 |
| 迁移前后执行 SHA-256 校验 | 解包、改包或重写 `Patch.mpkdb` |
| 自动规划下载所需空间缺口 | 承诺某个逻辑包 100% 写入扩展盘 |
| 检查断链、重复副本和错误指向 | 把逻辑包标签当作物理文件所有权 |
| 安全切换扩展存储目录 | 在游戏或启动器运行时移动资源 |
| 一键释放 E 并恢复普通文件 | 替官方承诺任何账号处罚结论 |

## 官方更新与卸载

官方补丁器通过普通文件句柄写入已路由容器时，新增字节会沿符号链接进入扩展卷。若启动器采用“新文件替换旧文件”，链接也可能被普通文件替换，所以更新后应运行“检查全部映射环境”。

官方更新可以合法改变文件长度和哈希。菜单中的“接受选中包的官方更新”会先验证 D 盘入口仍指向清单目标，并比较双端 SHA-256；通过后才把新哈希记为可信基线，旧值保留在版本历史中。

官方卸载逻辑包后，磁盘可用空间不一定立刻增加同等大小。止戈实测中，补丁器将约 2.70 GiB 条目标记为删除，但当轮只物理压实约 25.89 MiB，因为仍有公共资源留在混装容器里。详细证据和“逻辑删除量 / 物理回收量”的区别见 [官方卸载与空间回收实验](./docs/STORAGE-RECLAIM.md)。

## 风险边界，请认真看一次

- 本项目使用 Windows 官方提供的 NTFS 文件符号链接机制，不接触战斗逻辑、账号数据和反作弊进程。
- 官方公开文档没有对游戏资源符号链接给出书面许可，第三方项目无法替官方承诺“绝不会封号”。高度谨慎的用户应先向官方客服取得书面确认。
- 启动器未来版本可能改变文件更新或删除方式。第一次迁移后，请执行官方资源校验并进入游戏实测。
- 工具拒绝在检测到游戏或启动器进程时修改映射；遇到异常先关闭两者，再运行映射环境检查。
- 不要把账号、UDID、完整日志、含个人目录名的截图或游戏资源文件上传到 Issue。

微软文档说明，普通文件访问会跟随符号链接到目标，而标准 `DeleteFile` 删除的是链接本身，不会自动删除目标。这也是项目必须分别审计 D 盘入口和 E 盘实体的原因。

## 常见问题

<details>
<summary><strong>能不能把“止戈”完整地直接下载到 E 盘？</strong></summary>

当前不能可靠做到。官方补丁器会把一个逻辑包分散写入全部主容器，空间预检仍读取游戏目录所在卷。工具会先迁出覆盖空间缺口的完整容器，再让官方启动器下载；只有落入已路由容器的新增字节会进入 E 盘。
</details>

<details>
<summary><strong>为什么官方卸载了资源，E 盘上的腾挪批次还在？</strong></summary>

官方卸载处理逻辑条目，本工具管理物理容器位置。两套状态彼此独立。健康容器可能仍含大量公共资源，所以“修复映射状态”不会删除它们；想清空扩展盘时点击对应行的【释放 E】。
</details>

<details>
<summary><strong>扩展盘目录以后还能换吗？</strong></summary>

可以。点击“选择或切换位置”，工具会逐文件复制到新目录、校验、切换原路径链接，再删除旧实体。同一分区内换目录只需要“最大单个容器 + 256 MiB”的临时空间；跨分区切换需要新卷容纳全部剩余映射。
</details>

<details>
<summary><strong>机械硬盘能不能作为扩展盘？</strong></summary>

文件系统只要是 NTFS，工具层面可以工作；实际加载速度仍受硬盘随机读取能力影响。高频访问资源更适合 SSD，机械盘更适合低频内容或临时周转。
</details>

<details>
<summary><strong>Windows 提示脚本来源未知怎么办？</strong></summary>

项目当前没有商业代码签名证书。请只从本仓库 Releases 下载，对照发布页提供的 SHA-256；仍不放心时，可以直接阅读 `.ps1` 源码并从源码运行。不要从网盘二次打包或陌生群文件获取。
</details>

## 命令行审计

普通用户优先使用 GUI。需要查看计划、写自动化或审计脚本时再展开：

<details>
<summary><strong>PowerShell 示例</strong></summary>

```powershell
# 只读分析
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Analyze `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\YYSLS-Storage-Router-data'

# 预演迁移 3.5 GiB
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Migrate -MoveGiB 3.5 `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\YYSLS-Storage-Router-data'

# 执行迁移
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Migrate -MoveGiB 3.5 -Execute -AcceptCompatibilityRisk `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\YYSLS-Storage-Router-data'

# 完整校验
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action Verify `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\YYSLS-Storage-Router-data'

# 预演清空 pvp 标签下的映射；确认后追加 -Execute
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action ReleaseMapping -PlanLabel pvp `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\YYSLS-Storage-Router-data'

# 预演切换扩展存储目录
powershell -NoProfile -ExecutionPolicy Bypass -File .\router.ps1 `
  -Action RelocateStore `
  -GameRoot 'D:\yysls' `
  -StoreRoot 'E:\YYSLS-Storage-Router-data' `
  -NewStoreRoot 'F:\YYSLS-Storage-Router-data'
```
</details>

## 深入了解

- [设计原理与事务边界](./docs/DESIGN.md)
- [官方下载行为实验](./docs/DOWNLOAD-EXPERIMENT.md)
- [官方卸载与物理空间回收](./docs/STORAGE-RECLAIM.md)
- [映射生命周期、残留和恢复](./docs/LIFECYCLE.md)
- [视频介绍流程与跨游戏类比](./docs/VIDEO-GUIDE.md)
- [贡献指南](./CONTRIBUTING.md)
- [安全问题报告](./SECURITY.md)

## 参与项目

欢迎提交兼容性结果、文档修正和可复现的问题。一个有价值的 Issue 通常包含：

- Windows 版本与文件系统；
- 官方启动器版本；
- 迁移容器数量与 `Verify` / `Audit` 结果；
- 官方资源校验结果；
- 已脱敏的最小日志片段。

请不要上传任何 `.mpk` 游戏资源。本项目只分享工具代码、实验方法和可审计结论。

## 许可与声明

代码以 [MIT License](./LICENSE) 发布。项目与网易或《燕云十六声》官方没有隶属、授权或背书关系；游戏名称与相关商标归其权利人所有。

参考资料：

- [Microsoft：mklink](https://learn.microsoft.com/windows-server/administration/windows-commands/mklink)
- [Microsoft：创建符号链接](https://learn.microsoft.com/windows/win32/fileio/creating-symbolic-links)
- [Microsoft：符号链接对文件系统函数的影响](https://learn.microsoft.com/windows/win32/fileio/symbolic-link-effects-on-file-systems-functions)
- [《燕云十六声》PC 安装指引](https://www.yysls.cn/news/update/20241225/40412_1200141.html)
- [《燕云十六声》公平运营公告](https://www.yysls.cn/news/update/20241225/40412_1157210.html)
- [官方 PC 分包下载说明](https://www.yysls.cn/news/official/20260612/37780_1304101.html)
