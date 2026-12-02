# SF6 Expanded Settings

A Street Fighter 6 REFramework.NET plugin that adds extra graphics and framerate options directly into SF6's native Graphics Options menu, with full multi-language support.

# Installation

Requires:
- [REFramework](https://github.com/praydog/REFramework) and the C# API (REFramework.NET). Currently requires installing a [REFramework-nightly](https://github.com/praydog/REFramework-nightly/releases) build.
- [SF6 Plugin Core](https://github.com/ZGako/SF6-Plugin-Core) (`00_SF6PluginCore.dll`, v1.0+).
- [.NET10 SDK](https://dotnet.microsoft.com/en-us/download/dotnet/10.0) Required for the C# API to function.

Suggested installation is through [Fluffy Mod Manager](https://www.nexusmods.com/site/mods/818) (or by manually extracting the plugin files into your Street Fighter 6 game folder under `reframework/plugins/managed/`).

# Features

All options are added directly to SF6's native **Options -> Graphics** menu.

## Anti-Aliasing Type

Located under **Options -> Graphics -> Basic Graphics Settings**.

- Replaces the default On/Off Anti-Aliasing toggle with direct selection between **FXAA**, **TAA**, **FXAA_TAA**, **SMAA**, and **None**.

## Render Scale (%)

Located under **Options -> Graphics -> Detailed Graphics Settings**.

- Adds a **Render Scale (%)** slider from **1%** to **300%** (default **125%**).
- Only available when **Internal Resolution** is set to **5** (with upscaling disabled), and automatically greys out if an upscaler is active.

## FG Battle Target Frame Rate

Located under **Options -> Graphics -> Basic Graphics Settings**.

- Adds a target framerate selector for Fighting Ground battles (including Training Mode, offline matches, and online matches) with options for **30**, **60**, **90**, **120**, **144**, **165**, **200**, and **240** FPS.
- Battle logic still runs at the standard 60Hz so frame data, timing, and online play remain unchanged, while rendering runs at your chosen framerate.
- **Above 60 FPS**: Smoothly interpolates fighters, animations, camera movement, projectiles, and cloth/hair physics across subframes, while preventing common high-FPS issues like doubled audio, flickering Drive/OD/Burnout effects, sped-up stage/cloth shaders, compressed afterimages, or dropped pause menu inputs.
- **At 30 FPS**: Runs at normal real-time game speed instead of slow motion.
- **Training Mode Compatibility**: Automatically reverts to 60 FPS whenever Training Mode's slow-motion Game Speed (`< 100%`) is active, then restores your chosen target framerate afterwards.
- Your selected target framerate is saved automatically between sessions.

# Credits & Thanks

- **[praydog](https://github.com/praydog/REFramework)**: Creating REFramework and its C# API.

