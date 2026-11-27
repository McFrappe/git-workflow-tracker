<p align="center">
  <img src="docs/icon.png" width="128" alt="Workflow Tracker icon">
</p>

<h1 align="center">Workflow Tracker</h1>

<p align="center">See your GitHub Actions runs from the macOS menu bar.</p>

## Features

- Shows the status of the latest workflow runs in the menu bar. The icon spins while a run is in progress.
- Shows the jobs of each run. Click a run to open it on GitHub.
- Sends a notification when a run completes.
- Supports more than one GitHub account. Each token is kept in the Keychain.
- Refreshes every 15, 30 or 60 seconds.
- Can start at login. Has no Dock icon.

## Requirements

- macOS 26 or later
- Xcode (the command line tools alone do not have the SwiftUI macro plugin)
- A GitHub personal access token:
  - Classic token: `repo` scope. It covers personal and organization repos.
  - Fine-grained token: Actions read access. It covers one owner.

## Download

1. Download `WorkflowTracker.dmg` from the [latest release](https://github.com/McFrappe/git-workflow-tracker/releases/latest).
2. Open it and drag `WorkflowTracker.app` to the Applications folder.
3. Open the app. macOS blocks it because it is not notarized.
4. Go to System Settings > Privacy & Security and click "Open Anyway".

## Release

Push a version tag. GitHub Actions builds the app and publishes the release.

```sh
git tag v0.1.0
git push git-workflow-tracker v0.1.0
```

## Build

```sh
./build.sh
```

The app is at `build/WorkflowTracker.app`.

If `xcode-select -p` shows `/Library/Developer/CommandLineTools`, build with Xcode:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./build.sh
```

To install it in `/Applications` and start it:

```sh
./build.sh install
```

## Use

1. Click the icon in the menu bar.
2. Paste your GitHub token.
3. Select the repositories to watch.
