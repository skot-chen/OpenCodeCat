# UsageCat

桌面上的一只小猫，顺手看一眼用量。支持 **OpenCode**（及兼容的中转）、**Command Code**、**Claude Code** 和 **Codex**，**macOS + Windows**，中文 / English 一键切换。

平时就是一只像素小猫加一个百分比，不占地方，能拖到屏幕任意位置。鼠标放上去会展开，5 小时、周、月三档用量各一条进度。点一下弹出详情，能看到重置时间和完整额度。

> 在线介绍页：https://skot-chen.github.io/UsageCat/
>
> 原名 OpenCodeCat（v1.2.0 起改名，因为不只支持 OpenCode 了）。从旧版升级不用重新设置。

## 下载

[Releases 最新版](https://github.com/skot-chen/UsageCat/releases/latest)：

- **macOS**（Apple Silicon，macOS 13 及以上）：下载 `UsageCat-macOS-arm64.dmg`，双击打开，把 UsageCat 拖进 Applications，再双击运行。安装包没有经过苹果公证，第一次打开如果被拦，到「系统设置 → 隐私与安全性」里点「仍要打开」。菜单栏和 Dock 都不占图标，桌面上只有这只猫。
- **Windows**（10 / 11）：下载 `UsageCat-Windows.zip`，解压后双击 `UsageCat.exe`，不用安装。exe 没有签名，如果出现「Windows 已保护你的电脑」，点「更多信息 → 仍要运行」。猫默认在右下角（任务栏上方），任务栏右边的托盘里也有一个小猫图标。

## 设置 key

第一次打开如果提示找不到 key，点详情面板右上角的齿轮：

- 类型：OpenCode / Command Code / Claude / Codex（Claude 和 Codex 不用填 key，见下面）
- 名称：随便填，自己区分渠道用
- Key：粘贴进去，默认脱敏显示；留空表示不更换
- 地址：默认已填好。OpenCode 换中转时改成对应的用量接口；Command Code 一般不用改

保存后自动刷新。key 只存本机（写在你自己用户目录下的文件里），不会上传到任何地方。

也可以不打开面板，提前准备好：

| 类型 | 文件 | 环境变量 | 其他 |
|---|---|---|---|
| OpenCode | `~/.opencode-usage-key` | `OPENCODE_GO_API_KEY` | |
| Command Code | `~/.opencodecat-commandcode-key` | `COMMANDCODE_API_KEY` | 登录过 Command Code 命令行（`cmd login`）就能直接用 |
| Claude Code | 不用 | `CLAUDE_CODE_OAUTH_TOKEN`（可选） | 登录过 `claude` 就能直接用 |
| Codex | 不用 | | 用 ChatGPT 账号登录过 `codex` 就能直接用 |

```bash
echo -n "你的key" > ~/.opencode-usage-key
chmod 600 ~/.opencode-usage-key
```

### Claude Code / Codex 说明

不用填 key：在终端用 `claude` 或 `codex` 登录过一次，选上对应类型就能用。

- Claude Code：读取命令行保存的登录（macOS 在钥匙串「Claude Code-credentials」，Windows / Linux 在 `~/.claude/.credentials.json`，或环境变量 `CLAUDE_CODE_OAUTH_TOKEN`），显示 5 小时和每周用量。只有 Pro / Max 订阅登录才有这些额度。
- Codex：读取 `~/.codex/auth.json`（或 `$CODEX_HOME/auth.json`），显示 5 小时和每周用量。需要用 ChatGPT 账号登录，只用 API key 登录的没有这些额度。
- 两家都没有月度额度，猫上显示每周用量。
- 登录信息只读取，不保存、不上传；本程序也**不会替你刷新登录**（刷新会把命令行自己的登录挤掉）。提示过期时，在终端运行一次 `claude` / `codex` 就好。
- 用的是非公开接口，以后改了可能需要更新。

### Command Code 说明

- 5 小时和每周用量来自 Command Code 的账单接口（`/alpha/billing/credits`），显示已用 / 上限（美元）。
- 官方接口只给剩余额度，月度上限按套餐估算：Go $10、GOAT $70、Pro $80、Max 10x $150、Max 20x $300、Teams Pro $40（来自社区工具 [cmd-usage](https://crates.io/crates/cmd-usage)）。其他套餐不显示月度，猫上显示每周用量。
- 这些是非公开接口，Command Code 以后改了可能需要更新。

## 用法

- 拖动：按住小猫拖，位置自动记住，下次打开还在原地
- 悬停：展开各档用量
- 单击：打开、关闭详情面板
- 右键：刷新、放回原位、中文 / English、隐藏、退出
- 详情面板右上角：`EN` / `中文` 切换语言，⚙ 设置

用量颜色：绿低于 40，黄低于 70，橙低于 90，红色 90 起。月度到 90% 会有一条提醒。每 60 秒自动刷一次。

## 从源码构建

- macOS：`./scripts/build-app.sh`（需要 Xcode 命令行工具）→ `dist/UsageCat-macOS-arm64.dmg`。`UsageCat --selftest` 跑解析逻辑自检。
- Windows：`powershell -File windows\build.ps1` → `windows\bin\UsageCat.exe`。用的是 Windows 自带的 C# 编译器，不用下载任何东西；会先跑一遍测试。
- 每次推送 GitHub Actions 都会在 Mac 和 Windows 上各编译、自检一遍；打 `v*` 标签会把两个安装包放进草稿 Release。

---

个人手搓的小工具，有问题提 Issue。

RunCat 像素猫贴图 © Kyome22 / menubar_runcat (MIT License)
