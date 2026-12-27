# hello-workbuddy

我的第一个 GitHub 仓库，由 WorkBuddy 协助创建，用于练习代码托管、网页制作与网络自愈脚本管理。

## 仓库内容

| 文件 | 说明 |
|---|---|
| `index.html` | 简洁的个人介绍网页，纯静态，双击即可在浏览器打开 |
| `scripts/github-hosts-autoheal.ps1` | GitHub 网络自愈脚本：检测 443 连通性，失效时自动从公共 DNS 重选最快 IP、更新 hosts 并刷新缓存，失败自动回滚 |

## 使用方法

### 查看个人介绍页

直接打开 `index.html`，或开启 GitHub Pages 后在线访问。

### 运行 GitHub 网络自愈脚本

以管理员身份打开 PowerShell 执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\github-hosts-autoheal.ps1"
```

常用参数：

- `-CheckOnly`：只检测，不修改 hosts
- `-Force`：强制重新解析并刷新 IP

脚本会自动备份 hosts（保留最近 5 份），运行日志写入同目录 `github-hosts-autoheal.log`。

## 关于这个仓库

- 账号：`RAIN-momo`
- 创建方式：通过 WorkBuddy 协助搭建
- 状态：练习项目，欢迎随时扩充
