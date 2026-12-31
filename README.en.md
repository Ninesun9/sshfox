<p align="center">
  <img src="SSHFox/Assets.xcassets/AppIcon-Mac.appiconset/icon_256x256.png" width="96" alt="SSHFox">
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

The two branches build independently. This guide covers the **Apple edition**. Conversation handoff currently works only between Apple devices.

## Start on your Mac and follow up on your phone

To explore an unfamiliar project, select a local folder or remote workspace on your Mac and ask the assistant:

> Find the application entry point, dependencies, and test commands. Cite the files you used. Start with a read-only inspection and wait for my approval before running tests.

![Mac task view with hosts and tasks on the left and workspace selection in the center](docs/images/mac-chat.png)

1. **Choose a host.** Add a host under Nodes (节点) or import it from `~/.ssh/config`. Verify its fingerprint through a trusted channel on first connection. In Tasks → New Chat (任务 → 新对话), type `@` to select the host.
2. **Set the scope.** Configure DeepSeek or an OpenAI-compatible provider in Settings. On Mac, you can also use [Codex CLI or Claude Code](docs/LOCAL_CLI_MCP.md) if you’ve already signed in locally. Check the working directory, proposed edits, and full commands before approving them.
3. **Review the results.** Inspect changes in Git Diff and compare logs in split terminals. Run long builds as background jobs and check their output and exit codes under Running (运行中).

On iPhone or iPad, connect from Servers (服务器) or tap **+** in Tasks to choose a server and directory. How you resume work depends on what you want to carry over.

| What to resume | How it works |
| --- | --- |
| AI conversation | Use the same SSH account, configure a model on each device, and enable [handoff](docs/HANDOFF.md) on both. Once the original task finishes or stops, fetch its history on the other device. |
| Interactive session | Use tmux on the remote host and reattach after reconnecting. Conversation history cannot restore a disconnected shell. |
| Long-running command | Start a background job and check its logs and exit code later. Pending approvals stay on the original device. |

## Choosing among multiple hosts

The Mac [Resource Center](docs/RESOURCE_CENTER.md) recommends hosts based on the job. It considers core count and load for computation, bandwidth and traffic for downloads, and free disk space for archives. You can exclude production hosts from automatic scheduling while keeping manual access.

![Mac resource monitor showing load, disk space, and sample times by host](docs/images/mac-monitor.png)

With Codex CLI installed and signed in on two or three servers, you can run jobs in parallel or split a workflow into stages such as downloading, processing, and archiving. Review each stage before approving the next. Selected files pass through your Mac. See [Remote Codex jobs](docs/MAC_CODEX.md).

## Data and permissions

- The system Keychain stores SSH credentials and model API keys. Providers may receive conversations, relevant source code, and tool output. Review the provider’s data practices even when using a local CLI.
- Handoff stores conversations and tool output in plain text under `~/.sshfox/tasks` on the remote account. Disabling handoff leaves existing uploads in place.
- File tools stay within the workspace. Approved shell commands run with the account’s permissions. Check the actual directory, host, and account before approving a command.

## Build from source

Requires macOS 15+, iOS 17+, or iPadOS 17+. Install Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) on a Mac and generate the project for your target platform.

```bash
git clone --branch mac https://github.com/Ninesun9/sshfox.git sshfox-mac
cd sshfox-mac
brew install xcodegen

# Mac
(cd mac && xcodegen generate)
open mac/SSHFoxMac.xcodeproj

# iPhone and iPad
(cd ios && xcodegen generate)
open ios/SSHFox.xcodeproj
```

Select a device and signing team in Xcode. Both projects share the [Swift core](SSHFox/Core). [SSHFoxMac](SSHFoxMac) contains Mac windows and scheduling logic. [Features](SSHFox/Features) contains mobile views and shared components. Edit [mac/project.yml](mac/project.yml) or [ios/project.yml](ios/project.yml) to change project settings.

[Jump hosts and port forwarding](docs/CONNECTIONS.md) · [Task board](docs/CONTROL_PLANE.md) · [Skills example](docs/SKILLS_EXAMPLE.md) · [Testing guide](docs/RELEASE_TESTING.md) · [Development guidelines](AGENTS.md)
