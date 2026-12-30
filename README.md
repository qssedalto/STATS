# KeyCat 统计归档

独立的 macOS 统计浏览器和 SQLite 备份程序。现有 KeyCat 或 DeskCat 负责采集，归档工具只读取它们的数据。需要 Apple Silicon、macOS 26 或更新版本，以及本机 Homebrew Python 3。

备份根目录为 `/Volumes/Macintosh SSD/Projects.localized/Backup.localized/KeyCat`，每日分片存放在 `Statistics Daily/YYYY-MM-DD.sqlite`。用应用左栏选一天浏览摘要，点分类查看完整名称排行与最近 100 条明细。不同类别的累计值单位可能不同，例如次数、毫秒、毫点或微米。

## 统计数据库

| 表 | 用途 | 主键 |
|---|---|---|
| `input_counts` | 老版分钟桶 | 毫秒时间戳、类别、名称、来源 |
| `input_events` | 细粒度统计、应用活动、距离及每日字符统计 | 毫秒时间戳、类别、名称、来源、记录起源 |
| `cat_daily_rewards` | 按日保存奖励统计 | 日期 |
| `statistics_records` | 兼容视图，统一旧桶和事件并保留时间精度 | — |
| `category_summary` | 浏览器打开日期时读取的预聚合摘要 | 类别 |
| `snapshot_info` | 备份时区、完成时间和输入文件指纹 | 键 |

新工具发现内置和外置盘的 KeyCat/DeskCat 统计主库、每日分片，以及备份根目录下的两种历史快照。只复制统计和奖励表，剪贴板原件由独立 LaunchAgent 归档，旧快照中的猫咪记忆不会复制到统计日档。日界线按已核对的 `Asia/Shanghai` 分区时区计算。

## 与原备份流程的关系

KeyCat 用文件夹书签保存用户选择的备份根目录，按设备 UUID 保存 `DeskCat Backups/<UUID>/DeskCatBackup.sqlite`。归档控制器默认按一小时检查，原版先在自己的串行队列提交统计写入，再执行 `VACUUM INTO`、合并每日分片、在副本写入猫咪记忆、做 `quick_check`，最后把暂存文件原子替换到目标。参见原仓库的 `mac/ArchiveController.swift` 与 `mac/InputStatisticsStore.swift`。

新工具保留按原主键合并并取较大计数的语义，避免对同一条出现在实时库、每日分片和过去快照中的记录重复计数。每次只处理有变化的日期。它只读打开 SQLite 源库及其已提交 WAL，逐源在同一事务读取统计表，在目标目录构建单日临时库，写入摘要并通过 `quick_check` 后再原子替换。保留已经归档的记录，源数据后续删除不会反向删除历史备份。如果源文件在复制期间发生变化，保留上次成功的日档并等待重试。此方法不调用旧应用的内部 flush，只能归档源库已经提交的记录。

LaunchAgent 在登录时和每小时检查已经结束的日期。外置盘暂时不可用时会在下一次检查重试。界面的「立即备份」也允许备份当天。多个备份请求通过文件锁互斥。

## 构建和查询

```sh
sh build.sh
sh install.sh "$PWD/build/KeyCat Stats.app"
/opt/homebrew/bin/python3 stats.py days
/opt/homebrew/bin/python3 stats.py summary 2026-12-11
/opt/homebrew/bin/python3 stats.py records 2026-12-11 -- keyboard
```

## 按键、快捷键与剪贴板原件

统计日档保留原库的 `category/name/source/origin`。原版采集器用 macOS 虚拟键码区分字母、数字行、功能键、方向键、编辑键、数字小键盘和国际键位，单独记录左右修饰键，快捷键按 Cmd、Ctrl、Opt、Shift、Fn 的顺序拼接。Shift 加普通字符属于打字，Shift 加功能键可以是快捷键。普通字符活动保留匿名计数，日聚合字符统计仍作为独立栏目读取。此工具继续使用原有采集数据，并从原版统计页面提取中文名称、按键符号和快捷键显示规则。排行按原名及来源分组，保留原名以便核对。

剪贴板监听使用原版的粘贴板变更确认、类型优先顺序和敏感标记排除规则，覆盖鼠标菜单复制和键盘复制。如果原应用的对应类别采集及原件归档已经启用，交由原应用处理；原应用运行时的隐私模式也会暂停监听。新记录按 UTC 日期进入 `~/Library/Application Support/KeyCat Stats/Clipboard` 的日库，外置盘离线时保留待导出的记录，重新可用时自动补导。

原件保持原版的外置位置 `KeyCat Backups/<设备 UUID>/ClipboardOriginals/YYYY-MM-DD`。文本使用首个非空行生成文件名，图片按原版格式和命名，文件选择写出路径 JSON。文件或目录本体由原版引擎以 1 MiB tar 数据块入库并计算 SHA-256，导出时逐块核验，写入编号子目录及树校验清单。历史补导只使用数据库中已保存的数据，不把当前路径上的文件冒充为历史内容；已存在的同名文件先校验，改动过的原件保留并报告冲突。

构建使用 `vendor/KeyCat` 内固定于 [KeyCat 提交 8041555](https://github.com/qssedalto/KeyCat/commit/8041555e2eab9fd35cc23dd3787634fd9a267402) 的两份源码，由 `prepare-source.py` 在本地生成编译输入。该目录保留上游许可证。

安装时会查找原备份中的 `ClipboardOriginals` 目录。如果存在多个设备目录，或要指定不同位置，请在运行 `install.sh` 或 `update.sh` 前将 `KEYCAT_CLIPBOARD_ORIGINALS` 设为目标目录的绝对路径。
