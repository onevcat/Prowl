# Simplified Chinese Glossary

Living document. Follow it for every `zh-Hans` value in `App/Sources/Localizable.xcstrings`, and
update it in the same change when a new term needs a decision. Background and tooling:
[000-plan.md](000-plan.md).

## Not translated

| Term | Write | Note |
| --- | --- | --- |
| Agent | Agent | Never 智能体 or 代理 |
| worktree | worktree | A git term. Lowercase inside a sentence; `Worktree` when it is a whole title, such as the menu name |
| Bundle (workflow) | Bundle | Same word as the DSL, the CLI, and the docs |
| Prowl, GitHub, Ghostty, SF Symbol, CLI, PR, URL, YAML, JSON | as is | Command names such as `prowl` and `gh` stay lowercase |

## Feature names

| English | 中文 |
| --- | --- |
| Shelf / Shelf View | 书架 / 书架视图 |
| spine / book | 书脊 / 书 (“Select Book 3” → 选择第 3 本书) |
| Canvas / card | 画布 / 卡片 |
| Agent Island / the island | Agent 灵动岛 / 灵动岛 |
| Active Agents | 活跃 Agent |
| Remote Mirror / mirror (v.) | 远程镜像 / 镜像 |
| Command Palette | 命令面板 |
| Workflow / Workflow History | 工作流 / 工作流历史 |
| Handoff / hand off | 交接 |
| Agent Profile / profile | Agent 配置 / 配置 |
| Agent Skills / skill | Agent 技能 / 技能 |

When “profile” and “configuration” meet in one sentence, write 设置 for “configuration”.

## Agent states

| English | 中文 |
| --- | --- |
| Working | 工作中 |
| Blocked | 需处理 |
| Done | 已完成 |
| Idle | 空闲 |

## Agent recovery and coordination

| English | 中文 |
| --- | --- |
| resume (an agent) | 恢复 |
| stopped at quit | 在退出时停止 |
| dispatch (n.) / dispatch receipt | 派发 / 派发回执 |
| coordination storage | 协调存储 |
| trust (a folder) | 信任 |

## Interface

| English | 中文 |
| --- | --- |
| pane / panel / tab | 窗格 / 面板 / 标签页 |
| split (n.) / split (v.) | 分屏 / 拆分 |
| sidebar / toolbar | 边栏 / 工具栏 |
| Dock / Finder / Trash / notch | 程序坞 / 访达 / 废纸篓 / 刘海 |
| badge | 标记 |
| tint (n.) / tint (v.) | 色调 / 着色 |
| font size | 字号 (增大字号, 减小字号, 重置字号) |
| built-in, bundled | 内置 |
| active | 活跃 for an agent; 进行中 for a run; 当前 for the focused pane |
| dismiss | 关闭 |
| Undo / Undo Removal | 撤销 / 撤销移除 |
| pin / Pin to top | 固定 / 置顶 |
| Reveal in Finder | 在访达中显示 |
| account | 账户 |
| In Place | 就地 |

## Git and GitHub

| English | 中文 |
| --- | --- |
| repository / workspace / branch | 仓库 / 工作区 / 分支 |
| pull request | 拉取请求 (keep `PR` where the source says PR) |
| Ready for review | 可审查 |
| check / job / task | 检查 / 作业 / 任务 |
| fetch / pull | 获取 / 拉取 |
| outgoing changes | 待推送的更改 |
| rebase / squash / merge | 变基 / 压缩合并 / 合并 |
| checkout (n.) | 检出 |
| symlink / link | 符号链接 / 链接 |
| clone (n.) / worktree (n.) / link (n.) in a count | 克隆 / worktree / 链接 (`1 个克隆`, `%lld 个链接`) |
| base ref / base branch | 基线引用 / 基线分支 (`Base branch` in a picker); 基准 for “relative to its base” |
| submodule / remote (a Git remote) | 子模块 / 远程仓库 |
| rate limit / rate-limited | 速率限额 / 已限流 (`GitHub 已限流至 %@`) |

## Scripts and workflows

| English | 中文 |
| --- | --- |
| Setup Script / Run Script / Archive Script | 初始化脚本 / 运行脚本 / 归档脚本 |
| run (n.) / execution | 运行 (运行记录 for an item in a history list) / 执行 |
| role / step / delivery / verdict / action | 角色 / 步骤 / 交付 / 判定 / 操作 |
| starter | 起始模板 |
| Attempt 3 / Invocation 3 / Round 3 | 第 3 次尝试 / 第 3 次调用 / 第 3 轮 |
| review (a Bundle) | 审阅 |
| unrestricted / least-restricted | 不受限制 / 限制最少 |

## Remote Mirror

| English | 中文 |
| --- | --- |
| Host / Client / device | 主机 / 客户端 / 设备 |
| pair / pairing code | 配对 / 配对码 |
| Take Over / Revoke / Forget | 接管 / 撤销 / 忘记 |
| mirror (n., one connected viewer) | 镜像 (`%lld 个镜像`) |
| Last seen / Last connected | 上次在线 / 上次连接 |
| listen / Start Listening / Stop Listening / the listener | 监听 / 开始监听 / 停止监听 / 监听 |
| this Mac / another Mac, the other Mac / saved Mac | 这台 Mac / 另一台 Mac / 已保存的 Mac |
| paired device | 已配对的设备 |
| prompt (a question that an agent shows in its pane) | 提示框 (提示词 is the text sent to an agent) |
| prompt line (of a shell) | 命令行提示符 |
| Alpha | Alpha (`Alpha 阶段` in a sentence) |

## SSH remote agents

| English | 中文 |
| --- | --- |
| SSH session / remote host | SSH 会话 / 远程主机 (主机 alone, as in Remote Mirror) |
| agent detection / Agents not detected | Agent 检测 / 无法检测 Agent (Prowl cannot read the pane, not “found none”) |
| read-only check | 只读检查 |
| its own (separate) SSH connection | 自己的 / 独立的 SSH 连接 |
| Turn On / Turn Off / Not Now | 开启 / 关闭 / 以后再说 |
| connected to / disconnected from %@ | 已连接到 %@ / 已断开与 %@ 的连接 |

## Remote projects

The UI calls a repository or folder on an SSH host a remote project. A folder in the remote
folder browser stays 文件夹.

| English | 中文 |
| --- | --- |
| remote project / project | 远程项目 / 项目 (a repository stays 仓库) |
| Add Remote Project | 添加远程项目 |
| folder (in the remote folder browser) / enclosing folder | 文件夹 / 上级文件夹 |
| through (a jump host) | 经由 |
| SSH configuration | SSH 配置 |
| target (of a host's SSH configuration) / reaches | 目标 / 指向 |
| Rebind Host / rebind | 重新绑定主机 / 重新绑定 |
| Connected / Not connected / Not answering | 已连接 / 未连接 / 无响应 |
| Connect Again | 重新连接 |
| host list | 主机列表 |
| is not available for remote projects / … yet | 远程项目不支持… / 暂不支持…, 暂时无法… |

## Config sync

| English | 中文 |
| --- | --- |
| sync / Sync Now / automatic sync | 同步 / 立即同步 / 自动同步 |
| settings folder / sync folder | 设置文件夹 / 同步文件夹 |
| Dedicated Home / profile home | 专用主目录 / 配置主目录 |
| instructions (`AGENTS.md`, `CLAUDE.md`) | 指令 |
| send / bring in (changes of other Macs) | 发送 / 拉取 (same word as pull) |
| conflict / conflict markers / resolve / mark as resolved | 冲突 / 冲突标记 / 解决 / 标记为已解决 |
| secret / token / key (a credential) / private key | 机密 / 令牌 / 密钥 / 私钥 |
| sign-in (saved credentials) | 登录信息 |
| backed up | 已备份 |
| visibility / private / public | 可见性 / 私有 / 公开 |
| cherry-pick / revert / bisect | 拣选 / 还原 / 二分查找 (the words of Git's own Chinese messages) |

## Sidebar groups, clipboard, and links

| English | 中文 |
| --- | --- |
| group / project group / Ungroup | 分组 / 项目分组 / 取消分组 |
| clipboard / paste / Allow / Deny | 剪贴板 / 粘贴 / 允许 / 拒绝 |
| link target / blocked | 链接目标 / 已阻止 |

## Playful copy

The loading messages of `App/Sources/App/AppLoadingView.swift` are jokes. Do not translate them
word for word: give each English line a Chinese line with a joke that works in Chinese developer
culture (`Aligning refs` → 正在对齐颗粒度, `Reducing agent flattery` → 正在帮 Agent 戒掉彩虹屁).

## Punctuation and spacing

- One space between Chinese and Latin letters or digits: `新建 worktree`, `第 3 次尝试`.
  No space next to Chinese punctuation.
- Full-width punctuation in Chinese text: `，。；：？！（）“”`. A shortcut hint is
  `归档（⌘↩）`.
- Ellipsis is `…`, never `...`. A dash between clauses is `——`.
- Keep arrows in paths: `设置 → 命令`. Put a UI label that is quoted in a sentence in `“”`.
- When a translation changes the order of two or more placeholders, number every one of them:
  `%1$@`, `%2$lld`. `make check-localization` rejects a mix of numbered and plain placeholders.
