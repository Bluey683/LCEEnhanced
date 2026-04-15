# LCE → Xbox Dev Mode Port Plan

## Overview

This plan covers porting the Minecraft Legacy Console Edition Windows64 source to run as a sideloadable Xbox Dev Mode package. The target is a UWP app container using the **Desktop Bridge (FullTrustProcess)** model — the Win32 executable runs inside the UWP sandbox rather than being rewritten as a native UWP app. This avoids having to replace the 4J libs entirely in the short term.

The plan is broken into 6 phases. Phases 1–3 are required to get anything running on hardware. Phases 4–6 bring it to a polished, fully playable state.

---

## Architecture Decision: Desktop Bridge

Xbox Dev Mode supports UWP apps. The Desktop Bridge (`windows.fullTrustProcess`) extension allows a UWP shell to launch a Win32 `.exe` as a trusted subprocess. This is how RetroArch and other Win32 ports work on Dev Mode.

**What this means:**
- `Minecraft.Client.exe` runs as a Win32 process — the 4J `.lib` files work without modification
- A thin UWP wrapper handles packaging, lifecycle, and the swap chain surface
- The main porting work is hooking D3D11 output into the UWP `CoreWindow` surface and redirecting filesystem access

**What this does NOT solve:**
- Xbox Live / Sentient services (dead APIs — must be stubbed)
- XACT audio (needs replacing with XAudio2)
- The Iggy/SWF UI renderer (separate concern — see Phase 6)

---

## Phase 1 — UWP Shell & Package Structure

**Goal:** Get a signed, deployable `.appx` package that Dev Mode will accept, even if it just shows a black screen.

### 1.1 — Create the UWP Shell Project

Create a blank UWP C++ project in Visual Studio targeting `UAP 10.0.19041.0` minimum. This is the shell — it owns the `CoreWindow` and lifecycle callbacks.

```
LCE.Xbox/
  LCE.Xbox.vcxproj      ← UWP shell project
  App.cpp               ← IFrameworkView implementation
  App.h
  Package.appxmanifest  ← Package identity, capabilities, FullTrustProcess declaration
  Assets/               ← Required store art (logos, splash)
```

### 1.2 — Package Manifest

The manifest must declare the `runFullTrust` capability and the `FullTrustProcess` extension pointing at `Minecraft.Client.exe`.

```xml
<Package>
  <Identity Name="BanditVault.LCE" Publisher="CN=BanditVault" Version="1.0.0.0" />

  <Applications>
    <Application Id="LCE" Executable="LCE.Xbox.exe" EntryPoint="LCE.App">
      <Extensions>
        <desktop:Extension Category="windows.fullTrustProcess"
                            Executable="Minecraft.Client.exe" />
      </Extensions>
    </Application>
  </Applications>

  <Capabilities>
    <rescap:Capability Name="runFullTrust" />
    <Capability Name="privateNetworkClientServer" />
  </Capabilities>
</Package>
```

### 1.3 — Asset Layout

The packaged app layout must include all game assets alongside the UWP shell and the Win32 executable:

```
Package root/
  LCE.Xbox.exe              ← UWP shell
  Minecraft.Client.exe      ← Win32 game executable
  Minecraft.World.dll       ← (if built as DLL — otherwise statically linked)
  Windows64Media/           ← Game assets (textures, sounds, etc.)
  res/                      ← Resource files
  [4J lib DLLs if any]
```

### 1.4 — Launch Bridge

The UWP shell's `App.cpp` launches the Win32 process via `Windows::ApplicationModel::FullTrustProcessLauncher`:

```cpp
void App::OnLaunched(LaunchActivatedEventArgs^ args)
{
    FullTrustProcessLauncher::LaunchFullTrustProcessForCurrentAppAsync();
}
```

**Deliverable:** A `.appx` that installs via Device Portal and launches (even if the game crashes immediately — the package infrastructure is confirmed working).

---

## Phase 2 — D3D11 Surface Hook

**Goal:** Get the game rendering into a surface the UWP compositor can display on screen.

This is the hardest phase. The game calls `C4JRender::Initialise(IDirect3DDevice9 *pDevice)` with an Xbox 360-era D3D9 device internally. On Windows64 the render lib wraps D3D11 under a GL-style API. The UWP `CoreWindow` needs to own the DXGI swap chain.

### 2.1 — Intercept DXGI Swap Chain Creation

The 4J render lib creates its own swap chain internally. On Xbox Dev Mode (UWP), the app doesn't own the HWND — `CoreWindow` does. The swap chain must be created against `CoreWindow` via `IDXGIFactory2::CreateSwapChainForCoreWindow`.

**Approach — DXGI Factory Hook:**

Create a shim DLL `dxgi.dll` placed alongside `Minecraft.Client.exe` that intercepts `CreateDXGIFactory`/`CreateDXGIFactory1`. When the render lib calls `CreateSwapChain`, intercept it and redirect to `CreateSwapChainForCoreWindow` using the `CoreWindow` pointer passed from the UWP shell via a named shared memory segment or environment variable.

```
[UWP Shell] → stores CoreWindow IUnknown* in named shared memory "LCE_COREWINDOW"
[Minecraft.Client.exe] → loads dxgi.dll shim
[dxgi.dll shim] → reads CoreWindow* from shared memory
                → intercepts CreateSwapChain
                → calls CreateSwapChainForCoreWindow instead
```

### 2.2 — Shared Memory IPC

The UWP shell writes the `CoreWindow` pointer and DXGI adapter LUID to a named shared memory block before launching the full trust process:

```cpp
// In UWP shell (App.cpp)
struct LCE_SharedData {
    IUnknown* coreWindowPtr;
    LUID adapterLuid;
};

// Write to named shared memory "Local\LCE_SURFACE_DATA"
// Then launch FullTrustProcess
```

```cpp
// In dxgi.dll shim (DXGIShim.cpp)
// On DLL attach, read shared memory
// Store CoreWindow* for use during swap chain creation
```

### 2.3 — Present Loop

Once the swap chain is created against `CoreWindow`, `Present()` calls from `C4JRender::Present()` flow normally through DXGI. No further intervention needed for rendering.

### 2.4 — Resolution

Xbox Dev Mode defaults to 1920×1080. The swap chain should be created at this resolution. The game's `IsHiDef()` and `IsWidescreen()` checks in `C4JRender` will return the correct values once the swap chain dimensions are known.

**Deliverable:** The game window renders visibly on the Xbox display. May have graphical glitches but geometry and textures are visible.

---

## Phase 3 — Input

**Goal:** Controller input works in-game.

### 3.1 — XInput Compatibility

`C_4JInput` internally wraps XInput. On Xbox Dev Mode, `XInput9_1_0.dll` (which the project already links against — see `CMakeLists.txt`) works correctly. No changes needed for basic button/axis/trigger input.

### 3.2 — Keyboard Input (On-Screen Keyboard)

`C_4JInput::RequestKeyboard(...)` calls the Xbox 360 system keyboard UI, which does not exist in Dev Mode. Replace with the UWP `InputPane` (software keyboard):

- Stub `RequestKeyboard` to fire a message to the UWP shell via named pipe or WinRT interop
- UWP shell shows `InputPane::GetForCurrentView()->TryShow()`
- Result is returned back to the Win32 process via the same channel

### 3.3 — Pad Connection

`IsPadConnected(int iPad)` maps directly to `XInputGetState`. Works as-is.

**Deliverable:** All four controller slots work. Button mappings, sticks, and triggers function correctly.

---

## Phase 4 — Storage & Save System

**Goal:** The game can save and load worlds.

The `C4JStorage` class is heavily tied to Xbox 360 content packages (`XCONTENT_DATA`), marketplace APIs, and TMS (Title Managed Storage). All of this is dead on Dev Mode. Replace with a flat-file storage shim.

### 4.1 — Filesystem Redirect

UWP restricts filesystem access to the app's local data folder. The Win32 process can access this via `GetEnvironmentVariable("LOCALAPPDATA")` or via a path injected by the UWP shell at launch.

All `StorageManager` file operations should be redirected to:
```
%LOCALAPPDATA%\Packages\BanditVault.LCE\LocalState\
```

### 4.2 — Save Game Shim

Replace `XCONTENT_DATA`-based save/load with direct file I/O:

| Original API | Replacement |
|---|---|
| `SetState(ESaveGameControl_Save, ...)` | Write save data to `LocalState\saves\{name}.bin` |
| `LoadSaveData(...)` | Read from `LocalState\saves\{name}.bin` |
| `GetSavesInfo(...)` | Enumerate `LocalState\saves\*.bin` |
| `DeleteSaveData(...)` | Delete file |
| `AllocateSaveData(uint)` | `malloc` |
| `SaveSaveData(bytes, ...)` | `fwrite` |

### 4.3 — DLC Shim

`GetDLCOffers`, `GetInstalledDLC`, `MountInstalledDLC` — stub these to return `EDLC_NoOffers` / `EDLC_NoInstalledDLC`. DLC content can be bundled directly in the package under `res/TitleUpdate/DLC/` and loaded as if already mounted.

### 4.4 — TMS Shim

Title Managed Storage (`ReadTMSFile`, `WriteTMSFile`, etc.) — stub to return `ETMSStatus_Fail`. These calls handle telemetry config and skin downloads; safe to no-op.

### 4.5 — MessageBox Shim

`RequestMessageBox(...)` calls the Xbox 360 system message box. Replace with a simple in-process modal that renders over the game using D3D11 directly, or route to the UWP shell for a native dialog.

**Deliverable:** World creation, saving, and loading work. Existing saves load correctly.

---

## Phase 5 — Audio

**Goal:** Sound and music play correctly.

The game uses XACT (Cross-platform Audio Creation Tool) via `.xgs`/`.xsb`/`.xwb` bank files. XACT is not available in UWP.

### 5.1 — Replace XACT with XAudio2

The audio banks are in `res/audio/`. Use Microsoft's `XACT3` → `XAudio2` migration path:

1. Parse `.xwb` wave banks directly (format is documented) to extract raw PCM/ADPCM data
2. Load `.xsb` sound banks to map cue names to wave entries
3. Implement a thin `XACT3`-compatible API surface that routes cue playback to `XAudio2`

Alternatively, use an open-source `.xwb`/`.xsb` parser such as the one from MonoGame's content pipeline, adapted for C++.

### 5.2 — Streaming Audio

`streamed.xwb` (background music) requires streaming. Implement XAudio2 streaming via `IXAudio2SourceVoice` with a ring buffer fed from the `.xwb` seek tables.

### 5.3 — Audio Shim DLL

Package the audio replacement as `xactengine3_7.dll` placed alongside `Minecraft.Client.exe`. The game loads XACT dynamically — the shim intercepts `IXACT3Engine` creation and returns the XAudio2-backed implementation.

**Deliverable:** All in-game sound effects and background music play correctly.

---

## Phase 6 — Sentient / Xbox Live Stubs

**Goal:** All live service calls are safely stubbed so the game never hangs or crashes waiting for a dead API.

### 6.1 — Sentient Telemetry

`SentientManager` fires analytics events to 4J's telemetry backend. Stub all `SentientManager` calls to no-ops. No gameplay impact.

### 6.2 — Xbox Live / Leaderboards

`XboxLeaderboardManager` calls `XUserGetInfo`, `XSessionCreate`, etc. — all require a valid dev account and sandbox. Stub to return failure codes gracefully. The game handles leaderboard failures gracefully already (offline mode exists).

### 6.3 — Network / Social

`PlatformNetworkManagerXbox` and `SocialManager` handle Xbox Live multiplayer sessions. Stub connection attempts to return a "network unavailable" state. Local LAN multiplayer (via `LCEMP` changes already in your fork) can be preserved.

### 6.4 — String Verification (TCR 92)

`RequestKeyboard` has an Xbox Live string verification path (TCR 92 compliance). Stub `XStringVerify` to always return success.

**Deliverable:** No crashes or hangs from dead live service calls. Offline singleplayer fully functional.

---

## Phase 7 — Polish & Packaging

**Goal:** Stable, distributable Dev Mode package.

### 7.1 — Splash Screen & Assets

Replace Xbox 360 `MinecraftIcon.png` and dashboard art with correctly-sized UWP assets:

| Asset | Size |
|---|---|
| `Square44x44Logo` | 44×44, 55×55, 66×66, 88×88, 176×176 |
| `Square150x150Logo` | 150×150 |
| `Wide310x150Logo` | 310×150 |
| `SplashScreen` | 620×300 |

### 7.2 — Frame Pacing

The game's present loop targets 60fps. Verify frame pacing on Xbox hardware — the UWP compositor may introduce tearing if vsync isn't set correctly in the DXGI swap chain (`DXGI_SWAP_EFFECT_FLIP_DISCARD` + `SyncInterval=1`).

### 7.3 — Memory Budget

Xbox Dev Mode UWP apps get a limited memory budget (varies by console generation — ~1GB on Xbox One, more on Series). Profile the game's working set and ensure it stays within budget.

### 7.4 — Final Package Build

```
MakeAppx.exe pack /d PackageContent\ /p LCE_Xbox.appx
SignTool.exe sign /fd SHA256 /a LCE_Xbox.appx
```

Deploy via Xbox Device Portal → My games & apps → Add → upload `.appx`.

---

## File Structure Summary

```
LCE.Xbox/                         ← Solution root
  LCE.Xbox/                       ← UWP shell project
    App.cpp / App.h               ← IFrameworkView, CoreWindow, FullTrustProcess launch
    Package.appxmanifest
    Assets/
  Shims/
    DXGIShim/                     ← dxgi.dll — swap chain redirect
      DXGIShim.cpp
    AudioShim/                    ← xactengine3_7.dll — XAudio2 backend
      AudioShim.cpp
      XWBParser.cpp / .h
      XSBParser.cpp / .h
    StorageShim/                  ← Storage & save system replacement (compiled into Minecraft.Client or injected)
      StorageShim.cpp
  PackageContent/                 ← Final package layout (generated by build script)
    LCE.Xbox.exe
    Minecraft.Client.exe
    dxgi.dll
    xactengine3_7.dll
    Windows64Media/
    res/
```

---

## Build Order

1. Build `MinecraftWorld.lib` + `Minecraft.Client.exe` from existing CMake (Windows64 target, Release)
2. Build `DXGIShim.dll` → rename to `dxgi.dll`
3. Build `AudioShim.dll` → rename to `xactengine3_7.dll`
4. Build `LCE.Xbox.exe` (UWP shell)
5. Run asset copy script → populate `PackageContent/`
6. `MakeAppx` → sign → deploy via Device Portal

---

## Risk Register

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| DXGI shim fails to intercept swap chain creation | Medium | High | Use Detours hook instead of DLL replacement |
| 4J render lib creates device before shim loads | Low | High | Delay game launch until shared memory is ready |
| UWP memory budget exceeded | Medium | Medium | Profile early; reduce texture mip levels if needed |
| Xbox One rejects unsigned package | Low | High | Ensure Dev Mode is active and cert is self-signed correctly |
| Audio bank format differs from documented spec | Medium | Medium | Dump raw audio from existing working build for comparison |
| `CoreWindow` pointer invalid when passed to shim | Medium | High | Marshal via `IInspectable` + `GetAbi` instead of raw pointer |
