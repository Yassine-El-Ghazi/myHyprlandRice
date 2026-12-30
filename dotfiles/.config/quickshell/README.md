# Quickshell panels

Hyprland starts Quickshell with `~/.config/quickshell/shell.qml` at login.
Use IPC to show or hide a panel in the running instance.

```sh
qs ipc call settings toggle
qs ipc call welcome toggle
```

In Welcome, click **Dotfiles Settings** or choose **Settings → Dotfiles Settings**.
Both controls run the first command, so clicking again hides the Settings window.
