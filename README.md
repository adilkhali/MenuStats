<img src="screenshots/icon.png" width="96" alt="MenuStats app icon">

# MenuStats

A small macOS menu bar app that shows CPU, GPU, RAM and network speed. Click CPU, GPU or RAM to see the five apps using it most. Click a ring in the menu to switch between readings. The gear opens settings, where you choose which readings are visible and whether the app starts at login. One reading always stays on. Needs macOS 13 or later and the Xcode Command Line Tools (`xcode-select --install`).

<img src="screenshots/menu-bar.png" width="202" alt="MenuStats in the menu bar showing CPU, GPU, RAM and network speed">

<p>
<img src="screenshots/main-menu.png" width="260" alt="The menu, with a ring for each reading and the top apps by CPU">
<img src="screenshots/settings.png" width="260" alt="The settings page, with a switch for each reading and for launch at login">
</p>

## Build

```bash
./build.sh && open ~/Applications/MenuStats.app
```

This quits any running copy and installs the new one in `~/Applications`.

## Remove

Turn off "Launch at login" in settings first if it is on, then run:

```bash
pkill -x MenuStats; rm -rf ~/Applications/MenuStats.app; defaults delete com.adilkhali.MenuStats
```

Then delete this folder.

## Notes

- RAM follows "Memory Used" in Activity Monitor, which includes purgeable memory and the memory macOS reserves for hardware.
- GPU comes from an undocumented system value. If a macOS update removes it, the app shows a dash.
- Network counts `en*` interfaces only (Wi-Fi and Ethernet), in bytes per second. Activity Monitor may show bits, which are 8 times larger.
- The app lists use `ps` for CPU, `top` for RAM and undocumented GPU counters. They only run while the menu is open. Helper processes are added to their app.
- CPU in the list is a share of the whole Mac. Activity Monitor shows a share of one core, so its numbers are higher.
- The network ring has no fixed maximum, so it fills against a recent peak.
- Holding Command and dragging the item off the menu bar makes macOS hide it. Turn it back on in System Settings > Menu Bar.
