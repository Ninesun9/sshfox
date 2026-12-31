<p align="center">
  <img src="resources/appicon.png" width="96" alt="SSHFox">
</p>

<h1 align="center">SSHFox</h1>

<p align="center"><a href="README.md">简体中文</a> · English</p>
<p align="center">
  <a href="https://github.com/Ninesun9/sshfox/blob/mac/README.en.md">Mac · iPhone · iPad</a> ·
  <a href="https://github.com/Ninesun9/sshfox/blob/windows/README.en.md">Windows</a>
</p>

SSHFox brings AI chat, SSH terminals, file transfers, and background jobs into one workspace. Work on a single host or choose different machines for compute, networking, and storage. SSH and SFTP work on their own. For AI features, choose your own model provider.

| Platform | Example workflow | Source |
| --- | --- | --- |
| Mac, iPhone, iPad | Review code and run tests on your Mac, then continue the conversation and check remote progress from your phone. | [mac](https://github.com/Ninesun9/sshfox/tree/mac) · SwiftUI |
| Windows | Grant hosts to client projects, ask AI to compare network paths and review job results, and keep multiple copies of important files. | [windows](https://github.com/Ninesun9/sshfox/tree/windows) · Go + Wails |

The two branches build independently. This guide covers the **Windows edition**. Conversation handoff currently works only between Apple devices.

## Start with a project

Suppose you’re researching two clients’ brands. Both teams can use the same public industry reports, but each needs its own internal files, job history, and deliverables. Create a project for each client, then decide which resources to share.

1. **Connect a host.** Add a host under Nodes (节点) and connect with a password or private key. Verify its fingerprint through a trusted channel on first connection. You can authorize automatic connections separately for each host that uses key authentication.
2. **Create a project.** Click **+** next to Projects (工作项目) and enter the organization and project names. An organization can have multiple projects. Unassigned hosts stay in your personal workspace.
3. **Grant access.** Choose permissions under Resource Access (资源授权). Switching projects changes the eligible hosts, job list, and conversations in the current window.
4. **Start work.** Configure DeepSeek or an OpenAI-compatible provider in Settings. You can also run jobs manually and use the terminal and file browser without a model.

| Access | What it allows |
| --- | --- |
| Organization only | Explicitly authorized projects within one organization can schedule jobs on the host. |
| Shared execution | Authorized projects across organizations can submit jobs to the same host. |
| Monitoring only | View metrics. The host is excluded from command execution and two-hop tests. |
| Export only | Export verified copies explicitly approved for sharing. This grants no permission to run jobs. |

## Test a plan in chat

Try this prompt with at least four online hosts that allow execution and have valid metrics for the project.

> Check network connectivity across these servers. Choose two ingress and two egress hosts. Test round-robin routing and simulate failover. If a test fails, try another combination and summarize the results. Do not deploy anything.

SSHFox filters hosts by project and measures SSH command response times. The model then selects candidate ingress and egress hosts. Two-hop checks send HTTPS HEAD requests to `example.com`. Simulated failover removes a host from the test pool while existing services continue running. The results compare paths at the time of sampling. They cannot establish sustained throughput or predict production failover behavior.

For standard AI jobs, review the account, directory, and command before execution. SSHFox sends the exit code and filtered log excerpts to your chosen model for review. It can retry up to twice using alternative read-only commands within the approved scope. Anything beyond that scope requires fresh approval.

## Save files and retrieve results

- **Background jobs.** Remote hosts need POSIX sh and nohup. Personal jobs live in `~/.sshfox/jobs` and project jobs in `~/.sshfox/projects/<project-id>/jobs`. Host policy determines whether processes survive after you close the window. Check job history after reconnecting to avoid duplicate submissions.
- **File copies.** In Data Resources (数据资源), register a regular source file or database export, choose destinations, and click Sync and Verify (同步并校验). Windows relays files, retains versions by content, and verifies copies again before export. Start each sync manually and keep the client online. Live database replication is unsupported.
- **Home hosts.** The home host initiates a restricted OpenSSH reverse tunnel. The desktop client verifies the home host independently through a verified relay. See the [data and relay guide](docs/DATA_PROTOCOL.md).

## Before handling client data

Project permissions govern scheduling within SSHFox. Shared SSH accounts may still have direct access to other projects’ files. Use separate accounts, storage permissions, or isolated environments for client work. Local administrators can manage hosts, terminals, and SFTP. Your model provider may receive prompts, anonymized metrics, and log excerpts. Keep secrets out of prompts.

Settings default to `%LOCALAPPDATA%\SSHFox`. Windows DPAPI protects model API keys and private key passphrases you authorize SSHFox to store under your Windows account. Back up `hosts.json` before using projects or the data catalog. Older clients may be unable to read newer settings. Copies are ordinary files. Maintain independent backups of critical data and practice restoring them.

## Build from source

Install Go 1.26+, Node.js 22.12+, npm, and Microsoft Edge WebView2 Runtime. The build script uses Wails v2.17.4. Run the following in Windows PowerShell.

```powershell
git clone --branch windows https://github.com/Ninesun9/sshfox.git sshfox-windows
Set-Location sshfox-windows
.\scripts\build.ps1
.\build\bin\SSHFox.exe
```

For development mode, run `.\scripts\build.ps1 -Dev`. Local tests start temporary SSH/SFTP services on the loopback interface. Job script tests require Git Bash. Build the frontend assets before running Go checks for the first time.

```powershell
npm --prefix frontend ci
npm --prefix frontend run build
node --test frontend/src/*.test.js
go test ./... -timeout 5m
go vet ./...
```

[Product design](docs/PRODUCT.md) · [Architecture](docs/ARCHITECTURE.md) · [Resource monitoring](docs/MONITOR.md) · [Verification notes](docs/VERIFICATION.md) · [Roadmap](docs/ROADMAP.md)
