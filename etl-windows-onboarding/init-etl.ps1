#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$GitLabUrl,

    [Parameter(Mandatory = $true)]
    [string]$EtlSshUrl,

    [string]$RepoPath = (Join-Path $env:USERPROFILE 'work\fpms'),
    [string]$SshKeyPath = (Join-Path $env:USERPROFILE '.ssh\id_ed25519_etl'),
    [switch]$UseExistingSsh,
    [string]$EtlBranch,
    [string]$GitName,
    [string]$GitEmail,

    [ValidateSet('Auto', 'Browser', 'PAT')]
    [string]$GitLabAuth = 'Auto'
)

$ErrorActionPreference = 'Stop'

function Invoke-SetupGit([string]$Step, [string[]]$GitArgs) {
    & $git @GitArgs
    if ($LASTEXITCODE -ne 0) { throw "$Step failed (Git exit $LASTEXITCODE)." }
}

function Quote-ForGitShell([string]$Value) {
    # Git invokes core.sshCommand through its shell. Quote even paths without spaces.
    $quote = [string][char]39
    $escapedQuote = $quote + '\' + $quote + $quote
    return $quote + $Value.Replace($quote, $escapedQuote) + $quote
}

function Resolve-SetupPath([string]$Path) {
    $provider = $null
    $drive = $null
    $result = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
        $Path, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem') { throw 'Use a filesystem path for the repository and SSH key.' }
    return $result
}

if ($GitLabUrl -match '\s' -or $GitLabUrl.Contains('\')) {
    throw 'Copy the plain HTTPS clone URL from GitLab.'
}
$gitLabUri = $null
if (-not [uri]::TryCreate($GitLabUrl, [UriKind]::Absolute, [ref]$gitLabUri) -or
    $gitLabUri.Scheme -ne 'https' -or $gitLabUri.UserInfo -or $gitLabUri.Query -or
    $gitLabUri.Fragment -or -not $gitLabUri.Host -or $gitLabUri.AbsolutePath -eq '/') {
    throw 'Use a GitLab HTTPS clone URL without a username, password, token, query, or fragment.'
}
$etlUri = $null
if ($EtlSshUrl -notmatch '^ssh://[A-Za-z_][A-Za-z0-9_.-]*@[^\s/@]+/[^\s]+$' -or
    $EtlSshUrl.Contains('\') -or
    -not [uri]::TryCreate($EtlSshUrl, [UriKind]::Absolute, [ref]$etlUri) -or
    -not $etlUri.Host -or $etlUri.Query -or $etlUri.Fragment -or $etlUri.AbsolutePath -eq '/') {
    throw 'Use an ETL Git URL such as ssh://user@etl.example.com/absolute/path/project.git.'
}

$repo = Resolve-SetupPath $RepoPath
$keySpecified = $PSBoundParameters.ContainsKey('SshKeyPath')
if ($UseExistingSsh -and $keySpecified) {
    throw 'Choose -UseExistingSsh to use the current configuration, or -SshKeyPath to select a key.'
}
foreach ($name in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE', 'GIT_SSL_NO_VERIFY') {
    if ([Environment]::GetEnvironmentVariable($name)) {
        throw "Open a regular local PowerShell with $name unset before initialization."
    }
}
if ($env:GCM_CREDENTIAL_STORE -and $env:GCM_CREDENTIAL_STORE -ne 'wincredman') {
    throw 'GCM_CREDENTIAL_STORE overrides Windows Credential Manager. Use a normal local PowerShell with that override unset.'
}

$git = (Get-Command git -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python -CommandType Application | Select-Object -First 1).Source
& $python -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)'
if ($LASTEXITCODE -ne 0) { throw 'Install Python 3.9+ and make it available as python on PATH.' }

& $git credential-manager --version | Out-Null
$helper = 'manager'
if ($LASTEXITCODE -ne 0) {
    & $git credential-manager-core --version | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Install Git for Windows with Git Credential Manager enabled.' }
    $helper = 'manager-core'
}
$sshOverrides = @('GIT_SSH', 'GIT_SSH_COMMAND', 'GIT_SSH_VARIANT', 'SSH_AUTH_SOCK') |
    Where-Object { [Environment]::GetEnvironmentVariable($_) }
if ($keySpecified -and $sshOverrides) {
    throw 'Existing SSH environment settings can override -SshKeyPath. Use -UseExistingSsh or unset those settings in this shell.'
}

$reuseSsh = [bool]$UseExistingSsh -or [bool]$sshOverrides
$agentRunning = $false
if (-not $reuseSsh) {
    $agent = Get-Service -Name ssh-agent -ErrorAction SilentlyContinue
    $agentRunning = $null -ne $agent -and $agent.Status -eq 'Running'
    if (-not $agentRunning -and -not $keySpecified) { $reuseSsh = $true }
}

if ($EtlBranch) {
    Invoke-SetupGit -Step 'Validate ETL branch name' -GitArgs @('check-ref-format', "refs/heads/$EtlBranch")
}
foreach ($url in $GitLabUrl, $EtlSshUrl) {
    $resolvedUrl = Invoke-SetupGit -Step 'Check Git URL' -GitArgs @('ls-remote', '--get-url', '--', $url)
    if ($resolvedUrl -cne $url) { throw 'A Git URL rewrite is active for one of the supplied addresses. Review Git url.*.insteadOf settings before continuing.' }
}

$cloneNeeded = $true
$repoArgs = @('-C', $repo)
if (Test-Path -LiteralPath $repo) {
    if (-not (Test-Path -LiteralPath $repo -PathType Container)) { throw 'RepoPath must be a directory.' }
    if (Get-ChildItem -LiteralPath $repo -Force | Select-Object -First 1) {
        if (-not (Test-Path -LiteralPath (Join-Path $repo '.git') -PathType Container)) {
            throw 'RepoPath contains files. Choose a new or empty directory for onboarding.'
        }
        $configuredVersion = & $git @repoArgs config --local --get etlOnboarding.version
        if ($LASTEXITCODE -ne 0 -or $configuredVersion -ne '1') {
            throw 'RepoPath is an existing checkout created outside this initializer. Choose a new directory.'
        }
        $currentGitLab = Invoke-SetupGit -Step 'Read GitLab fetch address' -GitArgs ($repoArgs + @('remote', 'get-url', '--all', 'gitlab'))
        $currentPush = Invoke-SetupGit -Step 'Read GitLab push address' -GitArgs ($repoArgs + @('remote', 'get-url', '--push', '--all', 'gitlab'))
        if (@($currentGitLab).Count -ne 1 -or @($currentPush).Count -ne 1 -or
            $currentGitLab -cne $GitLabUrl -or $currentPush -cne $GitLabUrl) {
            throw 'The existing gitlab remote differs from the supplied GitLab URL.'
        }
        $cloneNeeded = $false
    }
}

$sshInitial = ''
$sshRoutine = ''
if ($reuseSsh) {
    Write-Host 'Using your existing Git SSH configuration. Windows ssh-agent is optional.'
} else {
    $key = Resolve-SetupPath $SshKeyPath
    $separator = [IO.Path]::DirectorySeparatorChar
    $repoPrefix = $repo.TrimEnd($separator) + $separator
    if ($key.Equals($repo, [StringComparison]::OrdinalIgnoreCase) -or
        $key.StartsWith($repoPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Keep your SSH key outside the business repository.'
    }
    $sshDir = Join-Path $env:WINDIR 'System32/OpenSSH'
    $ssh = Join-Path $sshDir 'ssh.exe'
    $sshAdd = Join-Path $sshDir 'ssh-add.exe'
    $sshKeygen = Join-Path $sshDir 'ssh-keygen.exe'
    if (-not (Test-Path -LiteralPath $ssh -PathType Leaf)) {
        throw 'The selected SSH key requires Windows OpenSSH Client. Install it or use -UseExistingSsh.'
    }
    if ($agentRunning -and (Test-Path -LiteralPath $sshAdd -PathType Leaf) -and
        (Test-Path -LiteralPath $sshKeygen -PathType Leaf)) {
        if (-not (Test-Path -LiteralPath $key -PathType Leaf)) {
            if ((Test-Path -LiteralPath $key) -or (Test-Path -LiteralPath "$key.pub")) {
                throw 'The SSH key path or its public-key counterpart already exists. Choose another path or restore the matching pair.'
            }
            $keyParent = Split-Path -Parent $key
            if (-not (Test-Path -LiteralPath $keyParent -PathType Container)) {
                [IO.Directory]::CreateDirectory($keyParent) | Out-Null
            }
            Write-Host 'Creating a personal ETL SSH key. Set a passphrase when ssh-keygen prompts.'
            & $sshKeygen -t ed25519 -f $key -C 'etl-git'
            if ($LASTEXITCODE -ne 0) { throw 'SSH key generation failed.' }
        }
        if (-not (Test-Path -LiteralPath "$key.pub" -PathType Leaf)) {
            throw "The public key file is missing. Restore the matching $key.pub or select an existing key pair."
        }
        $keyDetails = & $sshKeygen -E sha256 -l -f "$key.pub"
        if ($LASTEXITCODE -ne 0 -or $keyDetails -notmatch 'SHA256:[A-Za-z0-9+/=]+') {
            throw 'Cannot read the SSH public key fingerprint.'
        }
        $fingerprint = $Matches[0]
        $loadedKeys = @(& $sshAdd -l -E sha256)
        if ($LASTEXITCODE -ne 0 -or -not ($loadedKeys -match [regex]::Escape($fingerprint))) {
            Write-Host 'Loading your ETL key into Windows ssh-agent.'
            & $sshAdd $key
            if ($LASTEXITCODE -ne 0) {
                Write-Warning 'ssh-add could not load the key. OpenSSH will prompt for its passphrase if needed.'
                $agentRunning = $false
            }
        }
    } else {
        $agentRunning = $false
        if (-not (Test-Path -LiteralPath $key -PathType Leaf)) {
            throw 'Without Windows ssh-agent, use -SshKeyPath with an existing private key or use -UseExistingSsh.'
        }
    }

    $sshBase = (Quote-ForGitShell $ssh.Replace('\', '/')) +
        ' -i ' + (Quote-ForGitShell $key.Replace('\', '/')) +
        ' -o IdentitiesOnly=yes -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no'
    $batchMode = if ($agentRunning) { 'yes' } else { 'no' }
    $sshInitial = "$sshBase -o BatchMode=no -o StrictHostKeyChecking=ask"
    $sshRoutine = "$sshBase -o BatchMode=$batchMode -o StrictHostKeyChecking=yes"
    if (-not $agentRunning) { Write-Host 'Using your key directly. OpenSSH may prompt for its passphrase.' }
}

$gitLabAuthority = $gitLabUri.GetLeftPart([UriPartial]::Authority)
$authMode = $GitLabAuth.ToLowerInvariant()
if ($GitLabAuth -eq 'Auto') {
    $authMode = if ($gitLabUri.Host -eq 'gitlab.com') { 'browser,pat' } else { 'pat' }
}
# The empty helper resets any inherited helpers for this checkout.
# Apply it to the clone itself too, before the new repo exists.
$config = @(
    'credential.helper=',
    "credential.helper=$helper",
    'credential.credentialStore=wincredman',
    "credential.$gitLabAuthority.provider=gitlab",
    "credential.$gitLabAuthority.gitLabAuthModes=$authMode"
)
$gitLabOptions = @()
foreach ($entry in $config) { $gitLabOptions += @('-c', $entry) }

if ($cloneNeeded) {
    $cloneArgs = @('clone', '--origin', 'gitlab', '--branch', 'main', '-c', 'etlOnboarding.version=1')
    $cloneArgs += $gitLabOptions
    $cloneArgs += @('-c', 'remote.pushDefault=gitlab', '--', $GitLabUrl, $repo)
    Write-Host 'Cloning GitLab main. Use your own GitLab account if Credential Manager prompts.'
    Invoke-SetupGit -Step 'Clone GitLab main' -GitArgs ($gitLabOptions + $cloneArgs)
} else {
    $helpers = @(& $git @repoArgs config --local --get-all credential.helper)
    if ($LASTEXITCODE -ne 0 -or $helpers.Count -ne 2 -or $helpers[0] -ne '' -or $helpers[1] -ne $helper) {
        throw 'The credential helper in this checkout has changed. Review the repository-local Git config before retrying.'
    }
    Invoke-SetupGit -Step 'Save GitLab auth mode' -GitArgs ($repoArgs + @('config', '--local',
        "credential.$gitLabAuthority.gitLabAuthModes", $authMode))
}

if (-not $GitName) {
    $GitName = & $git @repoArgs config --get user.name
    if (-not $GitName) { $GitName = Read-Host 'Git commit name' }
}
if (-not $GitEmail) {
    $GitEmail = & $git @repoArgs config --get user.email
    if (-not $GitEmail) { $GitEmail = Read-Host 'Git commit email' }
}
if ([string]::IsNullOrWhiteSpace($GitName) -or $GitName -match '[\r\n]' -or
    $GitEmail -notmatch '^[^\s@]+@[^\s@]+$') {
    throw 'Provide a commit name and a valid email. These are commit metadata, not login credentials.'
}
Invoke-SetupGit -Step 'Set commit name' -GitArgs ($repoArgs + @('config', '--local', '--', 'user.name', $GitName))
Invoke-SetupGit -Step 'Set commit email' -GitArgs ($repoArgs + @('config', '--local', '--', 'user.email', $GitEmail))

$remotes = Invoke-SetupGit -Step 'Read remotes' -GitArgs ($repoArgs + @('remote'))
if ($remotes -contains 'etl') {
    $currentEtl = Invoke-SetupGit -Step 'Read ETL fetch address' -GitArgs ($repoArgs + @('remote', 'get-url', '--all', 'etl'))
    if (@($currentEtl).Count -ne 1 -or $currentEtl -cne $EtlSshUrl) {
        throw 'The existing etl remote differs from the supplied ETL URL.'
    }
} else {
    Invoke-SetupGit -Step 'Add the Linux ETL remote' -GitArgs ($repoArgs + @('remote', 'add', 'etl', $EtlSshUrl))
}

if ($reuseSsh -and -not $cloneNeeded) {
    $priorSsh = & $git @repoArgs config --local --get core.sshCommand
    # Earlier versions saved this Windows OpenSSH command in the repository.
    $managedCommand = @'
^'(?:[^']|'\\'')*/System32/OpenSSH/ssh[.]exe' -i '(?:[^']|'\\'')*' -o IdentitiesOnly=yes -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o BatchMode=(yes|no) -o StrictHostKeyChecking=yes$
'@
    if (@($priorSsh).Count -eq 1 -and $priorSsh -match $managedCommand) {
        Invoke-SetupGit -Step 'Remove the old initializer SSH override' -GitArgs (
            $repoArgs + @('config', '--local', '--unset-all', 'core.sshCommand'))
        $priorVariant = & $git @repoArgs config --local --get ssh.variant
        if ($priorVariant -eq 'ssh') {
            Invoke-SetupGit -Step 'Restore Git SSH client detection' -GitArgs (
                $repoArgs + @('config', '--local', '--unset-all', 'ssh.variant'))
        }
    }
}

Write-Host 'If SSH prompts about a new host key, compare its fingerprint with the one supplied by the administrator.'
$etlFetchArgs = $repoArgs
if (-not $reuseSsh) {
    if (Test-Path -LiteralPath "$key.pub" -PathType Leaf) {
        Write-Host "ETL public key: $key.pub"
        Write-Host 'For first use, ask the ETL administrator to register only the .pub file for your Linux account.'
    }
    $etlFetchArgs += @('-c', "core.sshCommand=$sshInitial", '-c', 'ssh.variant=ssh')
}
try {
    Invoke-SetupGit -Step 'Fetch Linux ETL branches over SSH' -GitArgs ($etlFetchArgs + @('fetch', '--', 'etl'))
} catch {
    throw 'ETL Git fetch over SSH failed. Verify the SSH clone URL and repository read access. If terminal SSH works, try git ls-remote against the same SSH URL from this PowerShell.'
}
if (-not $reuseSsh) {
    Invoke-SetupGit -Step 'Save ETL SSH key selection' -GitArgs (
        $repoArgs + @('config', '--local', 'core.sshCommand', $sshRoutine))
    Invoke-SetupGit -Step 'Save Windows OpenSSH client type' -GitArgs (
        $repoArgs + @('config', '--local', 'ssh.variant', 'ssh'))
}
if ($EtlBranch) {
    Invoke-SetupGit -Step 'Find the requested ETL branch' -GitArgs ($repoArgs + @(
        'show-ref', '--verify', '--quiet', "refs/remotes/etl/$EtlBranch"))
}
Invoke-SetupGit -Step 'Fetch GitLab branches' -GitArgs ($repoArgs + $gitLabOptions + @('fetch', '--', 'gitlab'))
$oldTerminalPrompt = $env:GIT_TERMINAL_PROMPT
try {
    $env:GIT_TERMINAL_PROMPT = '0'
    Invoke-SetupGit -Step 'Verify cached GitLab HTTPS access' -GitArgs (
        $repoArgs + $gitLabOptions + @('-c', 'credential.interactive=false',
            'ls-remote', '--exit-code', '--heads', '--', 'gitlab', 'refs/heads/main')) | Out-Null
} finally {
    $env:GIT_TERMINAL_PROMPT = $oldTerminalPrompt
}
$upstream = Invoke-SetupGit -Step 'Check local main upstream' -GitArgs (
    $repoArgs + @('rev-parse', '--abbrev-ref', 'main@{upstream}'))
if ($upstream -cne 'gitlab/main') { throw 'Local main no longer tracks gitlab/main. Review its upstream before publishing.' }
$counts = (Invoke-SetupGit -Step 'Compare local main and GitLab main' -GitArgs (
    $repoArgs + @('rev-list', '--left-right', '--count', 'main...gitlab/main'))).Trim() -split '\s+'
if ($counts[0] -ne '0' -or $counts[1] -ne '0') {
    Write-Warning "Local main is $($counts[0]) ahead and $($counts[1]) behind gitlab/main. Start new releases from gitlab/main."
}

Write-Host "Ready: $repo"
Write-Host 'Local main tracks gitlab/main. Local branches and uncommitted changes are preserved on reruns.'
Write-Host 'Fetched branches:'
Invoke-SetupGit -Step 'List fetched branches' -GitArgs ($repoArgs + @(
    'for-each-ref', '--format=%(refname:short)', 'refs/remotes/gitlab/', 'refs/remotes/etl/'))
Write-Host 'Create a local release branch from gitlab/main, then select commits or merge the approved branch. See START-HERE.md.'
