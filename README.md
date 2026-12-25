# Install WorkBuddy AI on Ubuntu

Guides for installing the **international** WorkBuddy AI build ([workbuddy.ai](https://www.workbuddy.ai/)) on Ubuntu (x86_64).

| Language | File |
| --- | --- |
| English | [tutorial-install-workbuddy-ubuntu-en.md](./tutorial-install-workbuddy-ubuntu-en.md) |
| Bahasa Indonesia | [tutorial-install-workbuddy-ubuntu-id.md](./tutorial-install-workbuddy-ubuntu-id.md) |

Covers download, `.deb` install, Electron path-with-space fix, dock icon (`StartupWMClass`), the `update-workbuddy` updater, and troubleshooting.

> Use the international package `workbuddyai` (`workbuddy.ai`), not the China package `workbuddy` (`workbuddy.cn`).

## Updater (`update-workbuddy`)

The repository includes a user-level updater at [scripts/update-workbuddy.sh](./scripts/update-workbuddy.sh).

Install it for your user (no system-wide installation required):

```bash
mkdir -p ~/.local/bin
install -m 755 scripts/update-workbuddy.sh ~/.local/bin/update-workbuddy
```

Ensure `~/.local/bin` is on your `PATH`, then run:

| Command | Description |
| --- | --- |
| `update-workbuddy` | Check and install a newer version after confirmation |
| `update-workbuddy --check` | Check available updates without modifying the system |
| `update-workbuddy --force` | Reinstall the available version after confirmation |
| `update-workbuddy --version` | Display the installed `workbuddyai` version |
| `update-workbuddy --dry-run` | Show planned operations without downloading `.deb` or modifying system state |
| `update-workbuddy --help` | Display usage information |

See the English and Indonesian guides above for dependencies, safety mechanisms, known limitations, troubleshooting, recovery, and uninstallation of the updater.

## Compatibility

| Target | Status |
| --- | --- |
| Linux Mint 21.3 (Ubuntu 22.04 `jammy` base, x86_64) | Tested for read-only discovery (`--check`, `--dry-run`, `--version`) and mocked test suite; live privileged upgrade not yet tested |
| Ubuntu 26.04 LTS (x86_64) | Upstream install guide verified; updater live privileged upgrade theoretical / not yet tested |
| Ubuntu 22.04, 24.04; Linux Mint 21.x, 22.x (x86_64) | Theoretical compatibility (live privileged upgrade not yet tested in a disposable VM) |

## Attribution & Changelog

- Original installation guides forked from [pahmi-mf/install-workbuddy-ubuntu](https://github.com/pahmi-mf/install-workbuddy-ubuntu).
- See [CHANGELOG.md](./CHANGELOG.md) for notable changes.
