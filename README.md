# rs5k_io

REAPER Lua scripts for ReaSamplOmatic5000 (reaper sampler): auto-map samples, save and reload presets as SFZ, and control all instances globally.


## Why rs5k_io?

**ReaSamplOmatic5000 has three significant limitations:**
- Presets are saved in REAPER's binary project format — **not human-readable, not portable**: sample paths are absolute and break when you move files or change computer.
- Building a multisampled instrument is **long and tedious**: even with correctly named files, there is no automatic mapping from audio files to note/velocity zones.
- Adjusting a multisampled instrument is **awkward**: each RS5k instance has its own set of controls, so changing attack or release means editing dozens of instances one by one.

rs5k_io is a collection of scripts that solve these three problems:

![rs5kio](https://drive.google.com/uc?id=1tFdl8LCIcEWTzPMdOwxx8X9_uYhbC9Xm)

**Auto-mapping.** Point the scripts at a folder of samples and they build a fully mapped instrument automatically — pitch and velocity zones detected from filenames for melodic multisamples, General MIDI note assignment from keywords for drum kits. What would take 20 minutes of dragging and clicking takes seconds.

**Preset portability and sampler interoperability via SFZ.** RS5k presets are locked inside REAPER's project file. rs5k_io exports your mapping to SFZ, a plain-text format supported by dozens of samplers (Sforzando, Decent Sampler, LinuxSampler, and many more). You can save a preset, reload it later, share it, or open it in a completely different sampler — without rebuilding the mapping by hand. The reverse also works: import any SFZ file into RS5k, whether you created it with another tool or downloaded it. The SFZ produced here covers zone mapping only (note range, velocity range, root note, sample crop) — envelopes and filters are not included.

**Global instance control.** rs5k_io adds a master RS5k instance and links the ADSR of all slaves to it. One knob controls all instances simultaneously.


## Scripts

| File | Description |
|---|---|
| `multisamples_to_rs5k.lua` | Auto-detect note/velocity in filenames, create RS5k instances |
| `drumsamples_to_rs5k.lua` | Map a drum kit folder to RS5k via category detection |
| `multisamples_to_sfz.lua` | Auto-detect note/velocity from Media Explorer selection, write SFZ |
| `drumsamples_to_sfz.lua` | Scan a drum kit folder, detect categories, write SFZ |
| `sfz_to_rs5k.lua` | Import a SFZ file as RS5k instances on the selected track |
| `rs5k_to_sfz.lua` | Export RS5k instances from selected tracks to a SFZ file |
| `add_master_rs5k.lua` | Add a master RS5k and link ADSR of all instances |

## Requirements

- **REAPER** with Lua scripting support
- **[js_ReaScriptAPI](https://forum.cockos.com/showthread.php?t=212174)** — required by automap scripts (install via ReaPack)

## Installation

Copy `.lua` files to your REAPER scripts folder (usually `~/Documents/REAPER/Scripts/`) or load them via Actions > Load ReaScript.



---

## Getting started

### Mapping a drum kit

1. Create a new empty track in REAPER and select it.
2. Open the Media Explorer (View > Media Explorer) and browse to your drum samples folder.
3. Run `drumsamples_to_rs5k.lua`. The script scans the folder, groups files by drum type (kick, snare, hi-hat…), and creates one RS5k instance per MIDI note. A summary dialog appears when done.
4. Your drum kit is ready — each sound is on its standard General MIDI note (kick on C1, snare on D1, etc.).

To load a different kit, run the script again on the same track — the previous instances are removed first.

### Mapping a melodic instrument (multisamples)

1. Select a track.
2. Open the Media Explorer, browse to your sample folder, and optionally select specific files.
3. Run `multisamples_to_rs5k.lua`. The script reads note names and velocity layers directly from the filenames, builds zones automatically, and shows a confirmation dialog with a preview of what it detected before creating anything.
4. Confirm — the instrument is ready to play.

**File naming** — the script recognises note names anywhere in the filename: `C4`, `D#3`, `Bb2`, etc. Velocity layers can be named as indices (`vel1`, `vel2`, `vel3`) or as values (`vel42`, `vel85`, `vel127`). No particular separator is required — `piano_C4_vel1.wav`, `piano C4 vel1.wav`, and `pianoC4vel1.wav` all work.

To try different samples, run the script again.

### Sampling a VST instrument and mapping it

A track template is included (`track_templates/` folder) with MIDI items already named by note. It covers **5 octaves at 4 notes per octave** (every minor third: C, Eb, F#, A), with no velocity layers — a practical starting point. You can make your own templates for denser mappings.

1. Load the track template into your project.
2. Place your VST instrument on the loaded track and rename the track (e.g. `my_moog`).
3. In the render dialog: Source = **Selected media items**, Filename = `$track_$item`, Output = your target folder.
4. Render. Files will be named `my_moog_C3.wav`, `my_moog_Eb3.wav`, etc.
5. Run `multisamples_to_rs5k.lua` on the rendered folder.

### Saving and reloading a preset (SFZ)

RS5k presets live inside your REAPER project and are not portable. rs5k_io lets you save a mapping as a **SFZ file** — a small plain-text file that records which sample plays on which note and velocity.

**To export:** select one or more tracks with RS5k instances and run `rs5k_to_sfz.lua`. All instances across all selected tracks go into a single `.sfz` file you can archive, share, or reload later.

**To import:** select an empty track, run `sfz_to_rs5k.lua`, and pick your `.sfz` file. The mapping is recreated as RS5k instances.

SFZ is supported by many samplers (Sforzando, Decent Sampler, LinuxSampler…), so the same file can be loaded in other software. Note that the SFZ produced here covers **zone mapping only** (note range, velocity range, root note, sample offset) — envelopes, filters, and other per-region parameters are not included.

### Adjusting all instances at once

After loading a multisample, you may want to soften the attack or shorten the release across all 40 note zones at once — changing them one by one is not practical.

Run `add_master_rs5k.lua` on the track. It adds a "ghost" RS5k instance (no sample, labelled **MASTER**) and links the ADSR of all existing instances to it. From that point, moving any linked knob on the master updates every slave simultaneously.

The master starts with the parameter values of the first instance on the track, so the sound does not change when you add it.

---

## Reference

### Filename detection rules (multisamples)

No separator is required — the algorithm scans each filename for note names and standalone numbers in any order.

**Note** — matches `[A-G][#b]?<octave>` (e.g. `C4`, `D#3`, `Bb-1`, `A2`). The occurrence that varies across files is taken as the root note. Standalone MIDI numbers (0–127) are used as a fallback when no note name is found.

**Velocity** — standalone numbers in [1–127] that vary across files are detected as velocity. Three sub-modes:

| Pattern | Example | Loading strategy |
|---|---|---|
| Layer index | `piano_C4_vel1.wav`, `_vel2`, `_vel3` | FILE list — one RS5k per note zone, RS5k distributes layers evenly |
| Balanced values | `piano_C4_vel42.wav`, `_vel85`, `_vel127` | FILE list — one RS5k per note zone, RS5k distributes layers evenly |
| Custom values | `piano_C4_vel40.wav`, `_vel100`, `_vel127` | Separate RS5k per layer — velocity value is the upper bound of its zone (`vel40` → [0–40], `vel100` → [41–100]) |

*Layer index* is detected when velocity numbers form a compact sequence starting at 1 (1, 2, 3…). *Balanced* is detected when values are approximately equally spaced within a tolerance that scales with the number of layers. In both cases, the scripts minimise the number of RS5k instances by using FILE list mode: one instance per note zone regardless of how many velocity layers exist. For custom ranges, a separate instance is created per layer. The same detection applies on SFZ import (`sfz_to_rs5k`): regions sharing the same note zone with balanced/layer-index velocity splits are grouped back into a single FILE list instance.

**Zone assignment** — zones are split at the midpoint between consecutive detected values. Root notes at C3 (48), C4 (60), C5 (72) produce zones [0–53], [54–65], [66–127]. The first zone extends to MIDI 0, the last to MIDI 127.

### Drum keyword mapping

Files are matched by keyword in the filename (case-insensitive, separator-insensitive). `open_hh`, `open-hh`, `OpenHH` and `openhh` all match the keyword `openhh`. The first matching entry wins.

| Keywords | MIDI note(s) |
|---|---|
| kick, bassdrum, bass drum, bd | 36 |
| sidestick, rimshot, rim shot, rim | 37 |
| snare, snr, sd | 38, 40 |
| clap, snap | 39 |
| pedalhh, pedal hh, pedal hat, phh | 44 |
| openhh, open hh, open hat, ohh | 46 |
| hihat, hi-hat, hi hat, hh, chh, closedhh | 42 |
| crash, china, splash | 49, 57 |
| ridebell, ride bell, ride | 51 |
| cowbell, bell | 56 |
| tom | 41, 43, 45, 47, 48, 50 |
| shaker | 58 |
| tambourine, tamb | 54 |
| perc | 60, 62 |

When a category maps to multiple notes (e.g. snare → 38, 40), samples are distributed evenly across those notes. Within each note, multiple samples become velocity layers loaded as a FILE list.

Files that match no keyword are still mapped — one per note starting at MIDI 82, above the GM drum range (35–81). The summary dialog reports which notes were used.

### SFZ supported opcodes

| Opcode | Description |
|---|---|
| `sample` | Path to the audio file (relative to the SFZ) |
| `lokey` / `hikey` | Note range (name or MIDI number) |
| `pitch_keycenter` | Root note — the pitch at which the sample plays unshifted |
| `lovel` / `hivel` | Velocity range (0–127) |
| `offset` | Sample start offset in samples — exported from and imported into RS5k's crop start point |
| `end` | Sample end offset in samples — exported from and imported into RS5k's crop end point |

### Master instance — linked parameters

`add_master_rs5k.lua` links the following parameters from master to all slaves via REAPER's `PROGRAMENV/PLINK` system:

**Linked:** volume, pan, gain for minimum velocity, MIDI channel, attack, release, obey note-offs, loop, pitch adjust, pitchbend range, crossfade loop length, decay, sustain, note-off release, portamento.

**Independent per instance (not linked):** note range, pitch zone, sample file, velocity range, max voices, probability, round-robin mode.

### Limitations

**No round-robin.** RS5k supports round-robin and random playback modes, but rs5k_io does not configure them. To use round-robin, enable it manually per instance after import.

**Master linking homogenizes all slaves.** The master is initialised with the first slave's values, so the sound does not change when you add it. However, the first time you move a linked knob on the master, that value is broadcast to every slave. If your instances have different settings, they will converge.

**Media Explorer folder detection.** The automap scripts cannot detect the current Media Explorer folder automatically on any tested platform (Linux, Windows). A dialog prompts for the folder path; the last used path is remembered across sessions.

---



## Other tools for ReaSamplOmatic5000

All are accessible via ReaPack.

- [Tiagolr RS5K Mapper](https://github.com/tiagolr/ReaScripts) — graphical tool to set zones for RS5k instances; the most complementary to this collection.
- [MPL rs5k manager](https://forum.cockos.com/showthread.php?t=207971), [Readrum](https://forum.cockos.com/showthread.php?t=284566), [Mc sequencer](https://reaper.blog/2024/01/mcsequencer/) — scripts providing a GUI drum rack/sequencer built on RS5k.
- [Various scripts from MPL](https://github.com/MichaelPilyavskiy/ReaScripts) — one-shot utilities such as `mpl_Explode selected track RS5k instances to new tracks.lua`.
