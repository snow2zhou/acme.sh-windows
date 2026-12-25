# acme.sh Windows 一键启动器

在 Windows 上以**便携方式**部署和运行 [acme.sh](https://github.com/acmesh-official/acme.sh)：自动安装 Cygwin 运行环境、提供配置文件批量执行与交互式菜单、支持自动续期计划任务及 nginx/nssm 证书部署。

## 目录结构

| 文件 | 说明 |
| --- | --- |
| `acme-win.bat` | 双击入口，设置 UTF-8 代码页后调用 PowerShell 脚本 |
| `acme-win.ps1` | 主程序（环境管理、证书管理、预检、计划任务、配置文件执行等） |
| `acme-tasks.example.json` | 任务配置参考模板（含 10 个示例任务） |
| `acme-tasks.json` | 默认任务配置文件（存在时启动器优先执行；可从模板生成） |
| `acme-win-guide.html` | 图文/表格版详细说明文档，浏览器打开 |
| `README.md` | 本文件 |

运行后会在脚本目录生成：`.acme-env\`（Cygwin、setup 程序、`config.json` 环境配置）与 `.acme-home\`（acme.sh 程序、账户、证书与私钥）。**这两个目录包含私钥与凭据，不要公开分享。**

## 环境要求与限制

- Windows 7 及以上，Windows PowerShell 5.0 及以上（Win10/11 自带）。
- **脚本目录、`CygwinRoot`、`AcmeHome` 均不能包含空格**（acme.sh 的 `--home` 强制要求）。建议放在 `C:\acme\` 之类路径。
- 不写入系统目录，默认无需管理员权限；但涉及创建最高权限计划任务、重启 Windows 服务时需要以管理员身份运行 `acme-win.bat`。
- 默认 Cygwin 包：`bash,curl,ca-certificates,openssl,socat,unzip,zip,git,xxd,wget`；不安装 `cron` 包，自动续期使用 Windows 任务计划程序。

## 快速开始

### 首次使用

1. 把整个文件夹放到不含空格的路径，例如 `C:\acme\`。
2. 双击 `acme-win.bat`。
   - 若同目录已有 `acme-tasks.json`，提示时直接回车即执行该配置文件；输入 `m` 进入手动菜单。
   - 若没有默认配置文件，但存在其他 `*.json` 任务配置，可列出选择，或按 `g` 生成默认配置文件、按 `m` 进入手动菜单。
   - 一个配置文件都没有时，可手动输入参数执行，或生成 `acme-tasks.json`。
3. 进入手动菜单后选 `1` 安装环境：选择参数来源（默认配置 / 任务配置文件 `environment` 段 / 手动输入），下载 Cygwin 安装程序并安装，再输入 ACME 邮箱及是否创建自动续期计划任务 `acme.sh.cron`。

### 配置文件模式（推荐日常使用）

1. 复制 `acme-tasks.example.json` 为 `acme-tasks.json`，把 `enabled` 改为 `true` 的任务按需填好域名、验证方式和路径。
2. 双击 `acme-win.bat` 直接回车执行。
3. 执行前会先做环境预检；若发现 Cygwin / 必需工具 / acme.sh 未装好，会询问是否**按配置文件自动安装环境**，装好并复检通过后再继续执行证书任务。

### 菜单模式

双击 `acme-win.bat` 时输入 `m` 进入手动菜单，按编号操作，每次操作后按回车返回菜单。

## 配置文件说明

`acme-tasks.json` 支持以下顶层字段：

| 字段 | 说明 |
| --- | --- |
| `environment` | 覆盖运行参数：`Mirror`、`SetupUrl`、`SetupExe`、`CygwinRoot`、`CygwinManaged`、`AcmeHome`、`AcmeSource`、`Packages`、`Email`，路径支持相对脚本目录 |
| `persist_environment` | `true` 时把覆盖后的环境参数写回 `.acme-env\config.json`；默认仅本次运行生效 |
| `stop_on_error` | `true` 时任一任务失败即停止后续任务 |
| `tasks` | 任务数组；每项 `enabled` 为 `true`（或缺省）才执行，`description` 用作日志标题 |

支持的任务类型（`action`）：

| action | 对应 acme.sh 参数 | 常用字段 |
| --- | --- | --- |
| `issue` | `--issue` | `domains`、`validation`（webroot/standalone/alpn/dns/dns_api/apache/nginx）、`webroot`、`dns_provider`、`dns_env`、`email`、`keylength`、`server`、`force` |
| `renew` / `renew_all` | `--renew` / `--renew-all` | `domain`、`force` |
| `install_cert` | `--install-cert` | `domain`、`fullchain`、`cert`、`key`、`ca`、`reloadcmd`、`key_type` |
| `to_pkcs12` | `--to-pkcs12` | `domain`、`password`、`key_type` |
| `list` / `info` | `--list` / `--info` | `domain` |
| `remove` / `revoke` | `--remove` / `--revoke` | `domain` |
| `cron` | `--cron` | — |
| `custom` | `args` 原样传给 acme.sh | `args`（不要自行写 `--home`） |

**示例 7（安装证书到文件）** 演示了 Windows + nssm/nginx 的一体化写法：先 `icacls` 清理私钥 ACL 并授权给 nginx 服务账户，再自动创建最高权限计划任务 `acme-reload-nginx` 执行 `nginx -s reload`，最后立即触发。使用时把路径、域名和账户替换成实际值，并**以管理员身份运行 `acme-win.bat`**：

```json
"reloadcmd": "icacls \"C:\\certs\\example.com\" /grant \"SYSTEM:(RX)\" /T >/dev/null && icacls \"C:\\certs\\example.com\\privkey.pem\" /reset >/dev/null && icacls \"C:\\certs\\example.com\\privkey.pem\" /grant \"SYSTEM:(R)\" >/dev/null && schtasks /create /tn acme-reload-nginx /tr '\"C:\\nginx\\nginx.exe\" -s reload -p \"C:\\nginx\"' /sc once /st 00:00 /ru SYSTEM /rl highest /f && schtasks /run /tn acme-reload-nginx"
```

菜单 `8`「安装证书到文件」若检测到配置文件中有启用的 `install_cert` 任务，会询问是否直接按配置文件自动执行，否则逐项手动输入。

## 菜单功能一览

| 编号 | 功能 |
| --- | --- |
| 1 / 2 / 3 / 4 | 安装环境 / 更新环境 / 卸载环境 / 重装环境 |
| 5 / 6 / 7 | 查看证书 / 申请证书 / 更新证书 |
| 8 | 安装证书到指定文件（支持按配置文件自动执行，或手动输入） |
| 9 / 10 / 12 | 删除证书 / 撤销证书 / 导出 PFX |
| 11 | 立即执行一次自动续期（`--cron`） |
| 13 / 14 | 更新 acme.sh（在线 / 本地文件 / GitHub）/ 自定义命令 |
| 15 | 设置（镜像、目录、源、包、邮箱、任务配置路径） |
| 16 / 17 / 18 | 查看 acme.sh 帮助 / 查看运行环境与下载渠道 / 打开 HTML 文档 |
| 19 | 环境预检（只读检查并给出修复建议） |
| 20 / 21 | 创建 / 删除自动续期计划任务 `acme.sh.cron`（单独操作） |
| 0 | 退出 |

## 环境预检

预检为只读检查（仅做一次目录可写探测），覆盖 PowerShell 版本、核心文件、路径空格、环境配置文件 JSON、Cygwin 主目录与必需工具、setup 程序、包列表、镜像格式、acme.sh 来源与已安装版本、任务配置文件 JSON、自动续期计划任务；结果以 `[OK]` / `[!]` / `[X]` 显示并给出修复建议。

- 配置文件执行前自动预检；若环境未装好，可按配置文件一键安装后再继续。
- 手动菜单 `19` 或配置文件菜单 `8` 可随时单独预检。

## 自动续期计划任务

- 任务名 `acme.sh.cron`，`SC DAILY` 每天固定时刻（`00:MM`）运行 `acme.sh --cron`，**配置为"无论用户是否登录都运行"**，开机后无需登录即可后台执行（需电脑处于开机/唤醒状态）。
- 菜单 `20` 直接注册该 Windows 计划任务（在控制台掩码输入当前 Windows 账户密码），不依赖 Cygwin 是否装有 `crontab`；若已存在可删除重建。菜单 `21` 单独删除。
- 修改 Windows 账户密码后，任务内保存的凭据会失效，需重新执行菜单 `20`；在命令行可用 `schtasks /query /tn acme.sh.cron /v /fo list` 查询状态。
- 若 Cygwin 中曾手动安装过 `cron`/`crontab`，acme.sh 的 `--install` 会优先写 crontab；可用菜单 `20` 直接建立 Windows 计划任务，并按需要清理旧 crontab 条目。

## nssm + nginx 部署注意事项

通过 nssm 把 nginx 注册为 Windows 服务（通常运行账户为 `LocalSystem`）时，常见三个坑及处理方式：

1. **私钥 ACL 被拒绝（`error:80000005` / BIO_new_file failed）**：acme.sh 创建新私钥时调用 Cygwin `chmod 600`，Cygwin 会为模拟 POSIX 权限写入多条 `DENY` ACE。必须在 `reloadcmd` 中用 `icacls "<私钥>" /reset` 清除拒绝项，再 `icacls "<私钥>" /grant "SYSTEM:(R)"`（账户按 `sc qc nginx` 的 `SERVICE_START_NAME` 替换）。
2. **nssm 报 `SERVICE_PAUSED`**：nginx 启动失败后 nssm 进入暂停节流态，此时 `nssm start/restart` 会失败。可用 `nssm continue nginx` 取消节流，或 `nssm stop nginx` 待状态为 `STOPPED` 后再 `nssm start nginx`。
3. **平滑重载优先**：证书更新后推荐用提权任务执行 `"C:\nginx\nginx.exe" -s reload -p "C:\nginx"`，避免重启服务、不断连接也不触发 SCM 状态机；不要直接给 `Everyone` 授权私钥。

## 常见问题

- **"--home 路径不能包含空格"**：把脚本移到无空格路径，并在菜单 `15` 修改 `AcmeHome` / `CygwinRoot`。
- **"计划任务创建失败 / 密码错误"**：确认 Windows 账户密码正确、当前账户有权限；菜单 `20` 可单独重建，菜单 `21` 可先删除旧任务。
- **"Cannot init API ... error code: 23"（curl 23）**：`AcmeHome` 不可写、磁盘满或杀毒软件锁定，用菜单 `19` 检查工作目录可写性。
- **"Please update your account with an email address first"（ZeroSSL）**：在任务里加 `email` 字段或在菜单 `15` 设置默认邮箱，或改用 `server: letsencrypt`。
- **reloadcmd 中的引号/反斜杠被吃掉**：启动器已改为把命令写入临时脚本文件再交给 bash 执行，避免 Windows PowerShell 5.1 通过 `-c` 传参时剥离引号与反斜杠；配置文件中仍须按 JSON 规范写 `\"` 和 `\\`。

## 安全提示

- `.acme-home\` 含账户密钥、域名私钥与证书，`account.conf` 可能保存 DNS API 凭据；请勿上传公开仓库或发给他人。
- 分享脚本时只提供本目录下的 6 个文件，不要附带 `.acme-env\` 与 `.acme-home\`；配置文件中的邮箱、域名、路径与凭据请替换为示例值。
- 私钥尽量仅授予 nginx 服务账户读取权限，不要给 `Everyone` 授权。

## 更多文档

完整菜单说明、配置项与错误排查表见 `acme-win-guide.html`（用浏览器打开，或菜单 `18` 直接打开）。
