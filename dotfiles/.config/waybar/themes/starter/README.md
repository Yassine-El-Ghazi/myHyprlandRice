# Waybar Starter

Copy Starter to a new folder alongside it. The `-L` option copies the
contents of Stow-linked files so you can edit them independently.

```sh
cp -RL ~/.config/waybar/themes/starter ~/.config/waybar/themes/my-bar
```

1. Replace `Waybar Starter` on the first line of `my-bar/name` with a unique
   label such as `My Bar`. Walker selects the first matching label. Rofi uses
   the selected row.
2. Edit `my-bar/config` for the module layout and `my-bar/style.css` for styling.
3. Press `SUPER+CTRL+T` and choose **My Bar** in **Waybar theme**. The switcher
   saves the selection and runs the Waybar launcher.

Keep `config` at the theme root. Put `style.css` there or one level deeper for
each variant. Place `name` beside each stylesheet. Without a label, the switcher
derives one from the folder path.

Use only ASCII letters, digits, dots, underscores and hyphens in folder names.
The switcher skips the top-level `assets` folder.
