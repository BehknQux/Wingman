# Wingman

An immersive bird navigation mod for **Red Dead Redemption 2** (Story Mode).

Wingman spawns a small flock of birds when a map waypoint is set. The flock flies ahead of the player along the in-game GPS route and takes the route's branch at forks, so you can navigate without looking at the minimap. No HUD elements, markers, or arrows are added.

[![Wingman gameplay preview](https://img.youtube.com/vi/0571ftvPM2E/hqdefault.jpg)](https://www.youtube.com/watch?v=0571ftvPM2E)

## Features

- Reads the in-game GPS route and flies ahead of the player (default: 50 m).
- Adapts its speed every frame to match your current speed (on foot or mounted).
- Symmetric V-formation of 1 to 7 birds (odd counts have 1 leader at the tip; even counts have 2 side-by-side at the tip).
- Circles overhead when you stop moving or when the flock reaches the waypoint.
- Follows straight-line connectors when you or your waypoint are off-road.
- Pulls back with you if you ride in the opposite direction, and respawns nearby after fast travel.
- Optional lantern attached to each bird, plus optional warm night light.
- 8 bird species: Eagle, Vulture, Egret, Hawk, Crow, Owl, Raven, Canada Goose (plus optional Night Owl auto-switch).
- Experimental options for organic thermal wave motion and high-altitude swoop-in entry.

## Requirements

- Red Dead Redemption 2 (PC, Story Mode)
- [ScriptHookRDR2](https://www.dev-c.com/rdr2/scripthookrdr2/) by Alexander Blade (or ScriptHookRDR2 V2)
- An ASI loader (`dinput8.dll`, included with ScriptHookRDR2)
- [RedLua](https://www.nexusmods.com/reddeadredemption2/mods/1589) 0.6.4 or newer

## Installation

1. Install ScriptHookRDR2 and RedLua.
2. Copy the `RedLua` folder into your RDR2 directory (the folder containing `RDR2.exe`), so you have:
   ```text
   <RDR2 folder>\RedLua\Scripts\Wingman.lua
   ```
3. Launch the game and set a waypoint.

RedLua does not auto-run scripts by default. Load `Wingman.lua` from the RedLua menu (**F7**), or set `"autorun": true` in `RedLua\Settings.json`.

### Controls

- **F8** — Toggle the flock on/off
- **F9** — Cycle bird species
- **F7 → Scripts → Wingman.lua → Script's menu** — In-game settings (saved to `RedLua\Wingman_settings.txt`)

Without a numpad, navigate the RedLua menu with **Ctrl + Arrow keys**, **Ctrl + Enter** to select, and **Backspace** to go back.

### Uninstall

Delete `RedLua\Scripts\Wingman.lua` and `RedLua\Wingman_settings.txt`.

## Settings

- **Guide Flock** — On / Off
- **Bird Species** — Eagle, Vulture, Egret, Hawk, Crow, Owl, Raven, Canada Goose
- **Auto Species** — Automatically use Owls at night (default: Off)
- **Bird Count (V-Shape)** — 1 to 7
- **Formation Spacing** — 1 to 8 m
- **Distance** — 20 to 140 m ahead of the player
- **Gallop Lead Time** — Extra lead distance at speed (`speed * seconds`, 0 to 10 s)
- **Flight Height** — 1 to 20 m above the route
- **Catch-up Rate** — How quickly the flock corrects its distance
- **Bird Lantern** — On / Off
- **Night Light** — On / Off, with **Light Intensity** (0 to 40)
- **Experimental** — Organic Motion (varied wing beats & random thermal waves), High-Altitude Entry
- **Reset to Defaults**

## Testing

The repository includes an offline LuaJIT test harness (`test/run_tests.lua`) that simulates RDR2 natives and validates argument types and RedLua menu lifecycle rules:

```bash
luajit test/run_tests.lua RedLua/Scripts/Wingman.lua
```

## Known Issues

- Story Mode only (ScriptHookRDR2 closes the game if entering Red Dead Online).
- `F9` is also the default "teleport to waypoint" key in Rampage Trainer.
- At low flight heights in dense forest, birds can clip through tree branches.
- Where the GPS has no road, the flock flies in a straight line toward the waypoint.

## Credits

- **Alexander Blade** — ScriptHookRDR2
- **igor725** — RedLua
- **alloc8or** & **femga** — RDR3 native and asset research

## License

[MIT](LICENSE)
