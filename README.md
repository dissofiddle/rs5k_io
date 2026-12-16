# rs5k_io

**A sampling toolkit for REAPER, built around ReaSamplOmatic5000 (RS5k).** Autosample your VST instruments, turn a folder of samples into a playable instrument in seconds, save and share it as SFZ, and control all of its zones from a single set of knobs.


## Why rs5k_io?

**Building sampled instruments in REAPER is slow:**
- **Sampling a VST instrument** means rendering dozens of notes one by one, naming the files, then mapping them by hand.
- **Mapping samples is tedious**: even with correctly named files, RS5k has no automatic mapping from audio files to note and velocity zones.
- **Presets are locked in**: RS5k settings live in REAPER's project file, with absolute sample paths that break when you move files or change computer, and no other sampler can read them.
- **Adjusting an instrument is awkward**: each RS5k instance has its own controls, so changing attack or release means editing dozens of instances one by one.

rs5k_io is a collection of scripts that removes these four pain points:

![rs5kio](https://drive.google.com/uc?id=1tFdl8LCIcEWTzPMdOwxx8X9_uYhbC9Xm)

**Autosampling.** Put a VST instrument on the included track template and run one script: it renders every note, creates a new track with the RS5k instrument already mapped, and saves a SFZ of it. Sampling a synth across 5 octaves takes one click.

**Auto-mapping.** Point the scripts at a folder of samples and they build a fully mapped instrument automatically — pitch, velocity layers and round-robins detected from filenames for melodic multisamples, General MIDI notes from keywords for drum kits. What would take 20 minutes of dragging and clicking takes seconds.

**Preset portability and sampler interoperability via SFZ.** rs5k_io saves your instrument as SFZ, a plain-text format read by dozens of samplers (Sforzando, Decent Sampler, LinuxSampler…). Save a preset, reload it later, share it, or open it in another sampler, without rebuilding the mapping by hand. The reverse works too: import any SFZ into RS5k. See [SFZ supported opcodes](#sfz-supported-opcodes) for what is carried over (zones, crop and loop points, round-robin, volume, pan, velocity sensitivity, tuning, pitchbend range, ADSR, polyphony — no filters).

**Global instance control.** A master RS5k instance drives the main controls of all the others (volume, pan, ADSR, pitch, loop…): one knob changes every zone at once.


## Scripts

With ReaPack the scripts are installed under the **Sampler** category (helpers under **Sampler/utils**).

| File | Description |
|---|---|
| `multisamples_to_rs5k.lua` | Auto-detect note/velocity/round-robin in filenames, create RS5k instances |
| `drumsamples_to_rs5k.lua` | Map a drum kit folder to RS5k via category detection, with velocity/round-robin/pad tokens |
| `multisamples_to_sfz.lua` | Same detection as `multisamples_to_rs5k`, but writes a SFZ directly (no track or RS5k instances) |
| `drumsamples_to_sfz.lua` | Scan a drum kit folder, detect categories and velocity/round-robin/pad tokens, write SFZ directly |
| `sfz_to_rs5k.lua` | Import a SFZ file as RS5k instances on the selected track |
| `rs5k_to_sfz.lua` | Export RS5k instances from selected tracks to a single SFZ file |
| `add_master_rs5k.lua` | Add a master RS5k and link the main controls (ADSR, volume, pan, pitch…) of all instances, optionally sample start/end and loop start |
| `sample_track_from_items.lua` | Autosampling: render a VST track's note-named items and map them straight to a new RS5k track below it, with a SFZ saved alongside |
| `utils/export_selected_items_to_one_rs5k_on_velocity_layers.lua` | Put the selected items into a single RS5k instance as velocity layers (FILE list) |

## Requirements

- **REAPER** with Lua scripting support
- **[js_ReaScriptAPI](https://forum.cockos.com/showthread.php?t=212174)** (recommended, install via ReaPack) — opens your system's folder browser and "Save as" dialog. Without it the scripts still work: they ask for paths in a text field

## Installation

### Via ReaPack (recommended)

1. In REAPER: `Extensions > ReaPack > Import a repository...`
2. Paste this URL:
   ```
   https://github.com/dissofiddle/rs5k_io/raw/main/index.xml
   ```
3. `Extensions > ReaPack > Synchronize packages`, then install the scripts from `Extensions > ReaPack > Browse packages` (category **Sampler**).

### Manual

Copy the `.lua` files from `Sampler/` (and `Sampler/utils/` if needed) to your REAPER scripts folder (`Options > Show REAPER resource path`, then `Scripts/`) and load them via `Actions > Load ReaScript`. Track templates are in `track_templates/`: copy them to the `TrackTemplates/` folder of the same resource path.



---

## Getting started

### Mapping a drum kit

1. Create a new empty track in REAPER and select it.
2. Run `drumsamples_to_rs5k.lua`.
3. Pick your drum kit folder in the folder browser that opens (see [Choosing the sample folder](#choosing-the-sample-folder)).
4. The script scans the folder, groups files by drum type (kick, snare, hi-hat…) and by instrument within each type, and creates RS5k instances on the standard General MIDI notes (kick on C2 = MIDI 36, snare on D2 = MIDI 38, etc. — REAPER's default naming, where middle C is C4 = 60). A summary dialog appears when done.

To load a different kit, run the script again on the same track — the previous instances are removed first.

**File naming** — velocity layers and round-robin work the same way as for melodic multisamples (see [Filename detection rules](#filename-detection-rules-multisamples)), plus a drum-specific `pad<n>` tag to assign a fixed note directly. See [Drum keyword mapping](#drum-keyword-mapping) for the full naming rules, including how files without a `vel`/`rr` tag are handled.

### Mapping a melodic instrument (multisamples)

1. Select a track.
2. Run `multisamples_to_rs5k.lua`.
3. Pick your sample folder in the folder browser that opens (see [Choosing the sample folder](#choosing-the-sample-folder)).
4. The script reads note names, velocity layers and round-robins from the filenames and shows a preview of what it detected. Confirm — the instrument is ready to play.

**File naming** — the script recognises note names anywhere in the filename: `C4`, `D#3`, `Bb2`, etc. Velocity layers can be tagged with `v`, `vel`, or `l` followed by a number — as indices (`vel1`, `vel2`, `vel3`) or as values (`vel42`, `vel85`, `vel127`). No particular separator is required — `piano_C4_vel1.wav`, `piano C4 vel1.wav`, and `pianoC4vel1.wav` all work. Round-robin variations are tagged with `rr` followed by a number (`rr1`, `rr2`…) — samples that share the same note and velocity but differ only by their `rr` tag are chained as round-robin alternatives (see [Filename detection rules](#filename-detection-rules-multisamples)).

If every file shares the same note — or has no note at all, just velocity/round-robin tags (`clap_vel1_rr1.wav`…) — that's treated as a single instrument mapped across the whole keyboard rather than a detection failure. With no note at all, you're asked for a root note (default `C3`).

To try different samples, run the script again.

### Autosampling a VST instrument

A track template is included (`track_templates/` folder) with MIDI items already named by note. It covers **5 octaves at 4 notes per octave** (every minor third: C, Eb, F#, A), with no velocity layers — a practical starting point. You can make your own templates for denser mappings: each item just needs a note name (`C3`, `Eb3`…) as its name.

1. Load the track template into your project.
2. Place your VST instrument on the loaded track and rename the track (e.g. `my_moog`).
3. Select the track and run `sample_track_from_items.lua`. It asks where to save the SFZ, renders every item, creates a new RS5k track right below with the instrument mapped, and saves the SFZ with its samples in a subfolder named after it.

**Doing it by hand:** render the items yourself (Source = **Selected media items**, Filename = `$track_$item`), then run `multisamples_to_rs5k.lua` on the rendered folder.

### Choosing the sample folder

The mapping scripts (`multisamples_to_rs5k`, `drumsamples_to_rs5k`, `multisamples_to_sfz`, `drumsamples_to_sfz`) ask for the sample folder when you run them:
- with **js_ReaScriptAPI** installed, your system's folder browser opens (Windows Explorer, or the Linux/macOS file dialog);
- without it, a text field asks for the folder path.

The last folder used is remembered. With js_ReaScriptAPI, the multisample scripts also use the files selected in REAPER's Media Explorer if it is open with a selection.

### Saving and reloading a preset (SFZ)

RS5k presets live inside your REAPER project and are not portable. rs5k_io lets you save a mapping as a **SFZ file** — a small plain-text file that records which sample plays on which note and velocity.

**To export:** select one or more tracks with RS5k instances and run `rs5k_to_sfz.lua`. All instances across all selected tracks go into a single `.sfz` file you can archive, share, or reload later.

**To import:** select an empty track, run `sfz_to_rs5k.lua`, and pick your `.sfz` file. The mapping is recreated as RS5k instances.

After picking the output path, every SFZ-writing script (`rs5k_to_sfz.lua`, `multisamples_to_sfz.lua`, `drumsamples_to_sfz.lua`) asks whether to save copies of the referenced samples into a subfolder next to the SFZ, named after the SFZ itself (`besh.sfz` → `besh/`) — this makes the export self-contained and portable to another machine. Declining keeps the samples where they are: paths are written relative to the SFZ, with `../` when the SFZ sits in another folder (absolute only when the SFZ and the samples are on different drives).

SFZ is supported by many samplers (Sforzando, Decent Sampler, LinuxSampler…), so the same file can be loaded in other software. Note that the SFZ produced here covers **zone mapping** (note range, velocity range, root note, sample offset, loop points, round-robin) plus **volume, pan, velocity sensitivity, tuning, pitchbend range, ADSR envelope and polyphony** — filters and other per-region parameters are not included (see [SFZ supported opcodes](#sfz-supported-opcodes)).

### Adjusting all instances at once

After loading a multisample, you may want to soften the attack or shorten the release across all 40 note zones at once — changing them one by one is not practical.

Run `add_master_rs5k.lua` on the track. It adds a "ghost" RS5k instance (no sample, labelled **MASTER**) and links the ADSR and other main controls of all existing instances to it (see [Master instance — linked parameters](#master-instance--linked-parameters)). It asks whether to also link sample start/end and loop start — answer No if your samples were trimmed one by one. From that point, moving any linked knob on the master updates every slave simultaneously.

The master starts with the parameter values of the first instance on the track, so the sound does not change when you add it. Running it on a track that already has a master does nothing (a message tells you so).

---

## Reference

### Filename detection rules (multisamples)

No separator is required — the algorithm scans each filename for note names and standalone numbers in any order.

**Note** — matches `[A-G][#b]?<octave>` (e.g. `C4`, `D#3`, `Bb-1`, `A2`). The occurrence that varies across files is taken as the root note. Standalone MIDI numbers (0–127) are used as a fallback when no note name is found.

**Velocity** — tagged with a `v`, `vel`, or `l` prefix followed by a number (`v80`, `vel1`, `l2`). Three sub-modes, based on the set of detected values:

| Pattern | Example | Loading strategy |
|---|---|---|
| Layer index | `piano_C4_vel1.wav`, `_vel2`, `_vel3` | FILE list — one RS5k per note zone, RS5k distributes layers evenly |
| Balanced values | `piano_C4_vel42.wav`, `_vel85`, `_vel127` | FILE list — one RS5k per note zone, RS5k distributes layers evenly |
| Custom values | `piano_C4_vel40.wav`, `_vel100`, `_vel127` | Separate RS5k per layer — velocity value is the upper bound of its zone (`vel40` → [0–40], `vel100` → [41–100]) |

*Layer index* is detected when velocity numbers form a compact sequence starting at 1 (1, 2, 3…). *Balanced* is detected when values are approximately equally spaced within a tolerance that scales with the number of layers. In both cases, the scripts minimise the number of RS5k instances by using FILE list mode: one instance per note zone regardless of how many velocity layers exist. For custom ranges, a separate instance is created per layer. The same detection applies on SFZ import (`sfz_to_rs5k`): regions sharing the same note zone with balanced/layer-index velocity splits are grouped back into a single FILE list instance — unless their other opcodes differ (e.g. a different `volume` or `offset` per layer), since a FILE list instance has a single set of settings; they then get one instance each.

**Round-robin** — tagged with `rr` followed by a number (`rr1`, `rr2`…). Samples sharing the same note (and velocity layer, if any) that differ only by their `rr` tag are chained as round-robin alternatives: separate RS5k instances with a weighted probability chain (`1/N, 1/(N-1)… 1`) so each alternative has an equal chance of being picked, round-robin mode enabled, and "filter played notes" on so only one plays per hit. RS5k's FILE list can express velocity *or* round-robin, but not both in the same instance — when a note combines round-robin with several velocity layers, the scripts fall back to one explicit instance per (velocity zone, round-robin position) instead of a FILE list. The `_to_sfz` scripts write the equivalent as `seq_position`/`seq_length` opcodes on each `<region>`, since plain SFZ has no FILE list to auto-split.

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

**Velocity, round-robin, and pad tokens** — the same `v`/`vel`/`l` and `rr` tags described above for melodic multisamples work in drum filenames too, plus a drum-specific `pad<n>` tag (e.g. `pad1`): it bypasses keyword category detection entirely and assigns the fixed note `36 + (n-1)` (`pad1` → 36, `pad2` → 37…), so the category keyword, if present in the name, becomes purely descriptive text. Pad tags have priority: if a keyword-detected instrument would land on a note already used by a `padN`, it moves to its category's next free note, or to the overflow range (82+) when none is left, and the summary says so. All files sharing the same `padN` must otherwise be the same instrument (only `vel`/`rr` may differ) — a mismatch is treated as a naming mistake and aborts the script before anything is created or modified.

Within a category (or a shared `padN`), files are grouped into **instruments** by their base name with vel/rr tags stripped — two files are the same instrument only if the sole difference between them is a `vel`/`rr` tag. Each distinct instrument gets its own target note; when a category maps to multiple notes (e.g. snare → 38, 40), instruments are distributed evenly across those notes. **A bare number with no `vel`/`rr`/`pad` tag is treated as a different instrument, not a velocity layer** — `snare_01.wav` and `snare_02.wav` become two separate snares on two different notes, not two velocity layers of one snare. If a category has more instruments than notes, the extras spill onto notes above the GM drum range (82+), same as unrecognized files — velocity/round-robin layering on those instruments is preserved on overflow.

Files that match no keyword are still mapped — one per note starting at MIDI 82, above the GM drum range (35–81). The summary dialog reports which notes were used.

### SFZ supported opcodes

| Opcode | Description |
|---|---|
| `sample` | Path to the audio file (relative to the SFZ) |
| `lokey` / `hikey` | Note range (name or MIDI number). Absent: the whole keyboard. An inverted range is put back in order on import |
| `key` | Import only — shorthand for a single-note region: sets `lokey`, `hikey`, and (if `pitch_keycenter` is absent) the root note all at once |
| `pitch_keycenter` | Root note — the pitch at which the sample plays unshifted. If absent: the note of a `key=` or single-note region, otherwise SFZ's default (60) |
| `lovel` / `hivel` | Velocity range (0–127). Absent: all velocities. An inverted range is put back in order on import |
| `offset` | Sample start offset in samples — exported from and imported into RS5k's crop start point |
| `end` | Sample end offset in samples — exported from and imported into RS5k's crop end point. On import, an `end` beyond the file means the end of the file, and an `end` before `offset` is ignored (RS5k would otherwise play the sample backwards) |
| `loop_mode` | How the sample reacts to releasing the key. Absent (SFZ's default, `no_loop`): plays until the key is released, then fades out with the release — RS5k "Obey note-offs" on, loop off. `one_shot`: always plays the whole sample, releasing the key does nothing (drums) — RS5k "Obey note-offs" off. `loop_continuous` / `loop_sustain`: loops between `loop_start` and `loop_end` — RS5k loop on (RS5k requires note-offs for looping, and has a single loop switch, so the two SFZ loop modes behave the same). |
| `loop_start` / `loop_end` | Loop points in samples, used when `loop_mode` is a looping mode. RS5k has no separate "loop end" parameter — it reuses the sample end point, so `loop_end` always equals `end` on export, and overrides a plain `end` on import when loop is on. Legacy `loopstart`/`loopend` names are also accepted on import. Inverted loop points are put back in order; a `loop_start` before `offset` starts the loop at the offset. |
| `seq_position` / `seq_length` | Round-robin: `seq_position` is the 1-based index of this sample in the sequence, `seq_length` is the total count. Exported when RS5k's round-robin mode is on; on import, the probability chain (1/N, 1/(N−1)… 1) and "filter played notes" are set automatically. |
| `loop_crossfade` | Crossfade length at the loop point, in seconds (RS5k max 1 s) |
| `volume` | Volume in dB. On export: RS5k instance volume **plus the volume of its REAPER track**, so a kit spread over several tracks (kick, snare…) keeps its balance. On import everything lands on one track and the value goes on the RS5k instance only (range -inf…+6 dB; higher values are set to +6 dB and reported). Exported when not 0 dB |
| `pan` | -100 (left) … 100 (right). On export: RS5k pan plus the REAPER track's pan (added, kept within ±100 — exact when either is centred). On import: RS5k pan only. Exported when not centred |
| `amp_veltrack` | Velocity → volume sensitivity, -100…100 %. Maps to RS5k's "Gain for minimum velocity" — a gain added on top of Volume at the lowest velocity, faded out towards velocity 127 (Volume alone sets the level at 127): gain at the lowest velocity = 1 − amp_veltrack/100 (100 → -inf, 0 → 0 dB = no sensitivity, -100 → +6 dB). Always exported, since the scripts create instances with no sensitivity (0) while SFZ's default is 100. On import, a missing opcode means the SFZ default (100). RS5k's curve between the extremes may differ slightly from other samplers |
| `transpose` / `tune` | Pitch adjust: semitones + cents (RS5k range ±80 semitones). Exported when not 0 |
| `pitch_keytrack` | Only `0` is supported: RS5k's "ignore note" mode (same pitch on every key). Exported when that mode is on |
| `ampeg_attack` | Attack in seconds (RS5k max 2 s) |
| `ampeg_decay` / `ampeg_sustain` | Decay in seconds (10 ms…15 s) and sustain level in % (0…100, 100 % = 0 dB). A sustain without a decay gets the shortest decay (10 ms), like SFZ's default of 0. Exported when sustain is below 100 % |
| `ampeg_release` | Release in seconds. Up to 2 s uses RS5k's Release; longer (up to 4 s) uses "Release (note-off)" with its override switch on |
| `bend_up` / `bend_down` | Pitchbend range in cents. RS5k has a single symmetric range (0…12 semitones): on import the larger of the two is used; on export both are written (`bend_down` negative) when not the shared default of 2 semitones |
| `polyphony` | Max voices of the instance (1…64). Exported when not RS5k's default of 8 |

Values equal to what the rs5k_io scripts set by default are not written, so a freshly mapped instrument exports a minimal SFZ. On import, a missing opcode leaves the RS5k default untouched, except `amp_veltrack`, which follows the SFZ default (100 = velocity-sensitive). RS5k settings with no SFZ equivalent (portamento, MIDI channel) are not exported. Every opcode is optional: an SFZ without them loads exactly as before.

### Master instance — linked parameters

`add_master_rs5k.lua` links the following parameters from master to all slaves via REAPER's `PROGRAMENV/PLINK` system:

**Linked:** volume, pan, gain for minimum velocity, MIDI channel, attack, release, obey note-offs, loop, pitch adjust, pitchbend range, crossfade loop length, decay, sustain, note-off release, use note-off release override, portamento.

**Linked on request:** sample start offset, sample end offset, loop start. The script asks on launch. Answer **No** if the samples were trimmed one by one (for example after an SFZ import with `offset`/`end`/`loop_start`): linking makes every sample take the first sample's values, and since start and end are fractions of each file's length, samples of different lengths are cut at different times.

**Independent per instance (not linked):** note range, pitch zone, sample file, velocity range, max voices, probability, round-robin mode, filter played notes.

### Limitations

**Loop modes.** RS5k can't distinguish SFZ's `loop_continuous` from `loop_sustain` (a single on/off toggle), so both behave the same way when imported. RS5k's loop start is a time (max 30 s after the sample start offset), so very long loops can't be represented.

**No random mode.** SFZ's `lorand`/`hirand` random-playback opcodes (as opposed to round-robin's `seq_position`/`seq_length`) are out of scope.

**Master linking homogenizes all slaves.** The master is initialised with the first slave's values, so the sound does not change when you add it. However, the first time you move a linked knob on the master, that value is broadcast to every slave. If your instances have different settings, they will converge.

**Media Explorer folder.** The scripts can't read the folder currently open in REAPER's Media Explorer (no API for it on any tested platform), so they ask for it — see [Choosing the sample folder](#choosing-the-sample-folder).

---



## Other tools for ReaSamplOmatic5000

All are accessible via ReaPack.

- [Tiagolr RS5K Mapper](https://github.com/tiagolr/ReaScripts) — graphical tool to set zones for RS5k instances; the most complementary to this collection.
- [MPL rs5k manager](https://forum.cockos.com/showthread.php?t=207971), [Readrum](https://forum.cockos.com/showthread.php?t=284566), [Mc sequencer](https://reaper.blog/2024/01/mcsequencer/) — scripts providing a GUI drum rack/sequencer built on RS5k.
- [Various scripts from MPL](https://github.com/MichaelPilyavskiy/ReaScripts) — one-shot utilities such as `mpl_Explode selected track RS5k instances to new tracks.lua`.
