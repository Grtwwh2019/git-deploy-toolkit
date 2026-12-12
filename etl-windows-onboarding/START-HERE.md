# Windows ETL 新同事初始化

将整个 ZIP 解压到业务仓库之外，例如 `C:\tools\etl-windows-onboarding`。包里的 `init-etl.ps1` 用于初始化，`publish.ps1` 用于推送 GitLab `main` 并生成 Linux 部署包。

## 1. 首次配置

Windows 需要 Git for Windows（安装时包含 Git Credential Manager）、Windows OpenSSH Client、PowerShell 5.1+ 和 Python 3.9+（命令名为 `python`）。用自己的 Windows 账号打开 PowerShell。确认已连公司网络或 VPN，并拥有 GitLab 项目访问及 `main` 推送权限，以及 Linux ETL Git 仓库读取权限。

用普通 PowerShell 检查 SSH Agent：

```powershell
Get-Service ssh-agent
```

如果 OpenSSH Client 或服务缺失，请 IT 安装。如果服务未运行，请由有权限的人在管理员 PowerShell 执行以下命令，然后切回自己的普通 PowerShell 做初始化。

```powershell
Set-Service ssh-agent -StartupType Automatic
Start-Service ssh-agent
```

[Microsoft OpenSSH 密钥和 Agent 说明](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_keymanagement)

## 2. 运行初始化

从 GitLab 复制项目的 **Clone with HTTPS** 地址。Linux 地址使用 `ssh://用户名@主机[:端口]/绝对路径`。以下都是示例，请替换为工作环境的值。默认本地目录是 `%USERPROFILE%\work\fpms`，不传 `-EtlBranch` 就列出 Linux 远程分支，供你选择。

```powershell
Set-Location C:\tools\etl-windows-onboarding
$kit = (Get-Location).Path
$repo = "$env:USERPROFILE\work\fpms"

& "$kit\init-etl.ps1" `
  -GitLabUrl 'https://gitlab.example.com/team/project.git' `
  -EtlSshUrl 'ssh://your-linux-user@etl.example.com/absolute/path/project.git' `
  -RepoPath $repo
```

- **Linux SSH**。默认使用自己的 `%USERPROFILE%\.ssh\id_ed25519_etl`，缺少时生成，并提示设置私钥密码及加载到 Windows SSH Agent。已有适用的私钥和对应 `.pub` 时，可传 `-SshKeyPath '私钥文件路径'`。请 ETL 管理员把你的 `.pub` 公钥登记到你自己的 Linux 账号。第一次连接时，按管理员提供的指纹核对主机。若尚未登记而连接失败，登记后用原命令重试。只交公钥文件。
- **GitLab HTTPS**。Git Credential Manager 将凭据存进 Windows 凭据管理器。GitLab.com 默认提供浏览器登录或个人访问令牌选项；公司自建 GitLab 按 PAT 模式运行，首次按凭据窗口操作。若使用 PAT，请使用自己有 `write_repository` 权限的令牌，只填入 Credential Manager 的认证提示。公司已配置 Git Credential Manager 的浏览器 OAuth 时，可增加 `-GitLabAuth Browser`。令牌过期后再次登录。 [GCM 的 GitLab 支持](https://github.com/git-ecosystem/git-credential-manager/blob/main/docs/gitlab.md) · [GitLab 个人访问令牌](https://docs.gitlab.com/user/profile/personal_access_tokens/)
- **提交身份**。如果 Git 没有已有的提交姓名或邮箱，脚本会提示输入，并写入这个业务仓库的本地 Git 配置。也可以传 `-GitName`、`-GitEmail`。同事使用各自的身份和凭据。

成功时会显示两边的远程分支，以及本地 `main` 跟踪 `gitlab/main`。初始化只接受新目录、空目录或它此前创建的克隆。重复运行会更新远程分支信息，保留你的本地分支和工作区。Linux 远程会提供已经提交的内容。

## 3. 每次发布

业务仓库中运行以下命令。把示例分支名和工单号换成实际值。

```powershell
Set-Location $repo
git status --short
git fetch gitlab
git fetch etl
git switch -c release/WORK-ID gitlab/main
git log --oneline gitlab/main..etl/dev
```

只上线指定提交时，选 **Cherry-pick**。按照依赖顺序写入本次 SHA。

```powershell
git cherry-pick FIRST_COMMIT_SHA SECOND_COMMIT_SHA
```

整个开发分支都已验收时，也可以 **Merge**。先用 `git merge-base gitlab/main etl/dev` 确认有共同祖先，再检查 `git log --oneline gitlab/main..etl/dev` 及 `git diff --stat gitlab/main...etl/dev`，确认整批变更都在本次范围内。然后执行：

```powershell
git merge --no-ff etl/dev
```

解决冲突并完成 Cherry-pick 或 Merge 后，确认工作区干净，再运行：

```powershell
git status --short
git log --oneline gitlab/main..HEAD

& "$kit\publish.ps1" -RepoPath $repo -Remote gitlab -Branch main
```

`publish.ps1` 会捕获实际推送前的 GitLab `main`，在 GitLab 接受推送后生成 `packages\deployment_*.zip`。将业务部署包通过自己的发布渠道传到生产 Linux。生产基线应与该包的 Base 一致，解压后先做 Dry Run。部署时可指定新增和修改文件的权限、属主和属组，参见 [部署工具说明](README.md)。

若已经手动 Push，或 Push 成功但打包失败，使用提交记录中的准确 Base 和 Target 补包：

```powershell
& "$kit\package.ps1" -RepoPath $repo -Base '推送前SHA' -Target '推送后SHA'
```
