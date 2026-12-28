# MyPlugIn

Audio effects for MyDAW, built in as MyDAW's own plug-ins and also packaged
as AUv3 extensions for other hosts (Logic, ...).

| Effect | Subtype | Notes |
|---|---|---|
| MyReverb | `MRev` | Plate reverb: HPF, LPF, RT, PD, WIDTH, MIX ([Docs/MyReverb.md](Docs/MyReverb.md)) |
| MyDelay | `MDly` | Mono / Stereo / Doubler / Ping-Pong delay ([Docs/MyDelay.md](Docs/MyDelay.md)) |
| MyChannelStrip | `MStp` | 4-band EQ with spectrum, compressor, stereo section (phase L/R, L⇄R, WIDTH), output gain ([Docs/MyChannelStrip.md](Docs/MyChannelStrip.md)) |
| MyMaximizer | `MMax` | Mastering limiter: input gain, upward compression, look-ahead ceiling (10 ms latency), CLASSIC (attack/release) and MODERN (CHARACTER) modes, history graph ([Docs/MyMaximizer.md](Docs/MyMaximizer.md)) |
| MyChorusPan | `MChP` | Modulation in three modes, each with its own settings and an INIT button for the recommended ones: Chorus Pedal, Flanger Pedal, Auto Pan; SPEED lamp ([Docs/MyChorusPan.md](Docs/MyChorusPan.md)) |
| MyTuner | `MTun` | Chromatic / guitar tuner with a needle or strobe display and calibration (430–450 Hz); passes the sound through. MyDAW opens it from the transport bar, not as an insert ([Docs/MyTuner.md](Docs/MyTuner.md)) |
| MyDeEsser | `MDes` | Split-band de-esser: LR4 crossover (FREQ), look-ahead limiter on the consonant band only (2 ms latency), STEREO LINK, LISTEN, band graph and SIB / GR meters ([Docs/MyDeEsser.md](Docs/MyDeEsser.md)) |
| MyExpander | `MExp` | Expander for use as a noise gate: THRESH, RATIO, RANGE, ATTACK / HOLD / RELEASE, LOOK AHEAD (2 ms latency), draggable curve with the level now, GR meter ([Docs/MyExpander.md](Docs/MyExpander.md)) |
| MyOverDrive | `MOvd` | Clipping from hard to soft at 4x oversampling, ASYM, bit crusher (BITS, RATE), LOW CUT, TONE, LEVEL, MIX, and a picture of a sine before and after ([Docs/MyOverDrive.md](Docs/MyOverDrive.md)) |
| MyAmbient | `MAmb` | Studio room ambience for dry sources: BOOTH / STUDIO / WOOD / STONE, SIZE, MIC, DECAY, TONE, LOW CUT, WIDTH, ROOM, ROOM ONLY; the room from above and a graph of its reflections ([Docs/MyAmbient.md](Docs/MyAmbient.md)) |

In MyDAW they are "MyDAW: MyReverb" etc. (`aufx` subtype `MyDA`); in other
hosts "Toka: MyReverb" etc. (`aufx` subtype `Toka`). Subtypes, parameter
addresses and identifiers are saved in projects: never change them.

## Layout

```
Package.swift            one package; `plugIns` lists the effects
Sources/
  MyPlugInCore/          shared by every effect
    AudioUnit/           MyFXAudioUnit (base AU), MyFXParameter, MyFXKernel
                         (latencySamples is reported as the AU's latency),
                         MyFXExtensionViewController (AUv3 extensions)
    Editor/              editor in MyDAW's mixer look (300 x 424 unless an effect
                         sets MyFXAudioUnit.editorSize), with the channel name
                         from the host's AU contextName; meter rows (optional
                         CLIP lamp), vertical and horizontal faders
    Rendering/           render block, input/output peak meters
  MyReverb/, MyDelay/,   one folder per effect: Parameter, Kernel, AudioUnit, Editor
  MyChannelStrip/, ...
  MyPlugInCatalog/       the list of effects; hosts register them all from here
Tests/                   one test target per effect, plus Core and Catalog
Tools/
  new-plugin.sh          creates an effect from Templates/NewPlugIn
  make-host-project.py   writes Hosts/MyPlugInHost from Package.swift
  MyPlugInSnapshots/     writes every editor to PNG
Templates/NewPlugIn/     template effect (gain + mix) with tests
Hosts/MyPlugInHost/      MyPlugIn.app with one AUv3 extension per effect
Docs/                    per-effect notes
```

An effect is four files: its parameters (`MyFXParameter` enum), its signal
path (`MyFXKernel`), a small `MyFXAudioUnit` subclass, and its editor (fader
tapers and layout). Everything else - parameter tree, state, formats,
bypass, reset, rendering, meters, editor frame - comes from MyPlugInCore.

MyDAW compiles all of `Sources/` into its own single module, so:
- targets import each other only `#if canImport(...)`;
- type names carry a prefix: `MyFX...` in the core, `Reverb...`/`Delay...` in effects.

## Work

```sh
# Test everything (keep build products out of Google Drive)
swift test --scratch-path ~/Library/Caches/MyPlugIn-build

# Look at every editor
swift run --scratch-path ~/Library/Caches/MyPlugIn-build MyPlugInSnapshots ~/Desktop/editors

# New effect (name "My" + capital; four-character subtype)
Tools/new-plugin.sh MyChorus Chrs

# Into MyDAW, then build MyDAW
../MyDAW/scripts/sync-myplugin.sh
```

`new-plugin.sh` adds the effect to `Package.swift`, MyPlugInCatalog and the
host app; MyDAW lists it after the next sync and build, with no change in
MyDAW's code. For other hosts see [Hosts/MyPlugInHost/README.md](Hosts/MyPlugInHost/README.md).

## License

MIT License (see [LICENSE](LICENSE)). Copyright (c) 2026 ToshiSoftware.
