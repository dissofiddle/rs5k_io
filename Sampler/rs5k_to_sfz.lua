-- @description Export ReaSamplOmatic5000 instances as SFZ file
-- @author dissofiddle
-- @version 0.5
-- @about
--   Scans all selected tracks for RS5k (ReaSamplOmatic5000) instances and
--   writes a single SFZ file. All selected tracks' instances are always
--   merged into one flat group — as if they had all been on a single track
--   — regardless of note/velocity overlap between tracks. RS5k instances
--   inside FX Containers are also collected into the same group.
--   Exported opcodes: sample, lokey, hikey, pitch_keycenter, lovel, hivel,
--                     offset (if non-zero), end (if non-zero),
--                     loop_mode/loop_start/loop_end/loop_crossfade (if RS5k's
--                     loop is on), and when they differ from the defaults:
--                     volume and pan (RS5k instance + its REAPER track's
--                     volume/pan combined), amp_veltrack (always), transpose,
--                     tune, pitch_keytrack (=0 in
--                     "ignore note" mode), ampeg_attack, ampeg_decay,
--                     ampeg_sustain, ampeg_release, polyphony, bend_up/bend_down
--
--   RS5k's loop has no separate loop-end parameter — it reuses the sample-end
--   param, so loop_end always equals end when loop is on. Always exported as
--   loop_mode=loop_continuous (RS5k has a single on/off loop toggle, no
--   continuous/sustain distinction to tell apart).
--
--   After choosing the output path, asks whether to save copies of the
--   referenced sample files into a subfolder next to the SFZ (named after
--   the SFZ's own basename, e.g. besh.sfz -> besh/) — makes the export
--   self-contained and portable. Declining keeps the original behavior
--   (paths written relative to the SFZ, using ../ when needed; absolute only across different drives).

for key in pairs(reaper) do _G[key] = reaper[key] end

local IS_WIN = reaper.GetOS():find('Win') ~= nil
local SEP    = IS_WIN and '\\' or '/'

-- ---------------------------------------------------------------------------
-- MIDI number → note name (e.g. 60 → "C4")
-- ---------------------------------------------------------------------------
local NOTE_NAMES = {'C','C#','D','D#','E','F','F#','G','G#','A','A#','B'}

local function midi_to_note_name(n)
  n = math.floor(n + 0.5)
  local name = NOTE_NAMES[(n % 12) + 1]
  local oct  = math.floor(n / 12) - 1
  return name .. oct
end

-- ---------------------------------------------------------------------------
-- Check if a given FX on a track is a RS5k instance
-- (identified by the presence of "Note range start" at param index 3)
-- ---------------------------------------------------------------------------
local function is_rs5k(track, fx_idx)
  local ret, pname = reaper.TrackFX_GetParamName(track, fx_idx, 3)
  return ret and pname == 'Note range start'
end

-- ---------------------------------------------------------------------------
-- RS5k parameter scales (measured in REAPER 7.78 with
-- tests/tools/probe_rs5k_params.lua — see tests/tools/probe_output.txt):
--   0  Volume        amplitude = 2*norm  (0.5 = 0 dB, 1 = +6 dB, 0 = -inf)
--   1  Pan           0..1, 0.5 = centre
--   8  Max voices    voices = 1 + 63*norm
--   9  Attack        ms = 2000*norm
--   10 Release       ms = 2000*norm
--   15 Pitch adjust  semitones = 160*norm - 80
--   22 Crossfade     ms = 1000*norm
--   23 Loop start    ms = 30000*norm (from the sample start offset)
--   24 Decay         ms = 10 + 14990*norm
--   25 Sustain       amplitude = 2*norm  (0.5 = 0 dB)
--   26 Release (note-off) ms = 4000*norm, used when param 27 is on
-- ---------------------------------------------------------------------------
local LOOP_START_MAX_S = 30

local function round(x, step)
  step = step or 1
  return math.floor(x / step + 0.5) * step
end

-- Compact decimal formatting: 0.25 → "0.25", 3.0 → "3"
local function num(x, decimals)
  local s = string.format('%.' .. (decimals or 3) .. 'f', x)
  s = s:gsub('(%..-)0+$', '%1'):gsub('%.$', '')
  if s == '-0' then s = '0' end
  return s
end

-- Opcodes for the per-instance settings that have an SFZ equivalent.
-- Values equal to what the rs5k_io scripts create by default are omitted so
-- that a freshly mapped instrument exports the same SFZ as before.
local function read_extra_opcodes(track, fx_idx, mode_ignore_note)
  local P = function(i) return reaper.TrackFX_GetParamNormalized(track, fx_idx, i) end
  local ex = {}

  -- Volume and pan include the REAPER track's own volume/pan, so a kit
  -- spread over several tracks (kick, snare…) keeps its balance once it is
  -- reloaded on a single track (sfz_to_rs5k puts it all on the RS5k params).
  -- Only the track holding the RS5k counts: not parent folders, master, or
  -- other FX on the track.
  local track_vol = reaper.GetMediaTrackInfo_Value(track, 'D_VOL')
  local track_pan = reaper.GetMediaTrackInfo_Value(track, 'D_PAN')
  local vol = P(0) * 2 * track_vol
  if vol <= 0 then
    ex.volume = '-144'
  else
    local db = 20 * math.log(vol, 10)
    if math.abs(db) >= 0.05 then ex.volume = num(db, 1) end
  end

  -- Pans are added (exact when either one is centred), kept within ±100
  local pan = (P(1) - 0.5) * 200 + track_pan * 100
  pan = math.max(-100, math.min(100, pan))
  if math.abs(pan) >= 0.5 then ex.pan = num(pan, 0) end

  -- Velocity → volume (param 2 "Gain for minimum velocity", amplitude =
  -- 2*norm: 0 dB = no sensitivity, -inf = full). SFZ amp_veltrack: gain at
  -- the lowest velocity = 1 - veltrack/100. Always written, because SFZ's
  -- default (100) differs from the rs5k_io default (0).
  local veltrack = (1 - P(2) * 2) * 100
  ex.amp_veltrack = string.format('%d', round(math.max(-100, math.min(100, veltrack))))

  local semis = P(15) * 160 - 80
  local transpose = round(semis)
  local tune = round((semis - transpose) * 100)
  if transpose ~= 0 then ex.transpose = string.format('%d', transpose) end
  if tune ~= 0 then ex.tune = string.format('%d', tune) end

  -- Pitchbend range (param 16, semitones = 12*norm, symmetric). SFZ
  -- bend_up/bend_down are in cents; SFZ's default (±200) equals RS5k's (2).
  local bend = round(12 * P(16) * 100)
  if bend ~= 200 then
    ex.bend_up = string.format('%d', bend)
    ex.bend_down = string.format('%d', -bend)
  end

  local voices = round(1 + 63 * P(8))
  if voices ~= 8 then ex.polyphony = string.format('%d', voices) end

  local attack_ms = 2000 * P(9)
  if attack_ms >= 0.5 then ex.ampeg_attack = num(attack_ms / 1000, 4) end

  local decay_ms = 10 + 14990 * P(24)
  local sus = P(25) * 2
  local sus_pct = math.min(100, sus * 100)
  if sus_pct < 99.95 then
    ex.ampeg_decay   = num(decay_ms / 1000, 3)
    ex.ampeg_sustain = num(sus_pct, 1)
  end

  local release_ms
  if P(27) >= 0.5 then release_ms = 4000 * P(26) else release_ms = 2000 * P(10) end
  if math.abs(release_ms - 1) >= 0.5 then ex.ampeg_release = num(release_ms / 1000, 4) end

  if mode_ignore_note then ex.pitch_keytrack = '0' end
  return ex
end

-- Order in which the extra opcodes are written
local EXTRA_ORDER = { 'volume', 'pan', 'amp_veltrack', 'transpose', 'tune', 'pitch_keytrack',
  'ampeg_attack', 'ampeg_decay', 'ampeg_sustain', 'ampeg_release', 'polyphony',
  'bend_up', 'bend_down' }

-- ---------------------------------------------------------------------------
-- Read all relevant parameters from a RS5k FX instance.
-- Returns a table or nil if reading fails.
-- ---------------------------------------------------------------------------
-- Returns a list of region tables (multiple entries when the RS5k has a FILE list
-- with several samples, each getting a proportional slice of the velocity range).
local function read_rs5k(track, fx_idx)
  if not is_rs5k(track, fx_idx) then return nil end

  -- Note range (params 3 & 4, normalized 0–1 → 0–127)
  local lokey = math.floor(reaper.TrackFX_GetParamNormalized(track, fx_idx, 3) * 127 + 0.5)
  local hikey = math.floor(reaper.TrackFX_GetParamNormalized(track, fx_idx, 4) * 127 + 0.5)

  -- Pitch offset at lokey (param 5): normalized = (semitones + 80) / 160
  -- semitones = param5 * 160 - 80 = lokey - pitch_keycenter
  -- so pitch_keycenter = lokey - semitones
  local pitch_norm   = reaper.TrackFX_GetParamNormalized(track, fx_idx, 5)
  local pitch_offset = math.floor(pitch_norm * 160 - 80 + 0.5)
  local pitch_keycenter = math.max(0, math.min(127, lokey - pitch_offset))

  -- In MODE 1 (Ignore note), pitch_keycenter is unused by RS5k — fall back to lokey
  local _, mode_str = reaper.TrackFX_GetNamedConfigParm(track, fx_idx, 'MODE')
  local ignore_note = tonumber(mode_str) == 1
  if ignore_note then pitch_keycenter = lokey end
  local extra = read_extra_opcodes(track, fx_idx, ignore_note)

  -- Velocity range (params 17 & 18, normalized 0–1 → 0–127)
  local lovel = math.floor(reaper.TrackFX_GetParamNormalized(track, fx_idx, 17) * 127 + 0.5)
  local hivel = math.floor(reaper.TrackFX_GetParamNormalized(track, fx_idx, 18) * 127 + 0.5)

  -- Enumerate all loaded files (FILE list for velocity layers)
  local file_paths = {}
  local fi = 0
  while true do
    local _, p = reaper.TrackFX_GetNamedConfigParm(track, fx_idx, 'FILE' .. fi)
    if not p or p == '' then break end
    table.insert(file_paths, p)
    fi = fi + 1
  end

  local one_shot    = reaper.TrackFX_GetParamNormalized(track, fx_idx, 11) < 0.5
  local round_robin = reaper.TrackFX_GetParamNormalized(track, fx_idx, 20) >= 0.5
  -- RS5k's loop (param 12) only has an effect when note-offs are obeyed (its own
  -- label says "Loop (requires note-offs)"), so one_shot and loop are mutually
  -- exclusive — only read param 12 when not one-shot.
  local loop_on     = (not one_shot) and reaper.TrackFX_GetParamNormalized(track, fx_idx, 12) >= 0.5

  -- Sample start/end: params 13 and 14, normalized fraction of total sample duration.
  -- Loop start is param 23, same normalized-fraction-of-duration scale as params 13/14
  -- (assumed from the param naming/UI parallel with "Sample start offset" — not
  -- independently re-verified against a non-zero value in real REAPER). RS5k has no
  -- separate loop-end param — it reuses the sample-end param (14), so when loop is on,
  -- that same value is also exported as loop_end.
  -- Convert to integer sample counts using the first file's duration.
  local startpos, endpos, loopstart, loopend = nil, nil, nil, nil
  -- Loop crossfade (param 22): ms = 1000 * norm → SFZ loop_crossfade in seconds
  local loop_xfade = loop_on and reaper.TrackFX_GetParamNormalized(track, fx_idx, 22) or nil
  if loop_xfade and loop_xfade * 1000 < 0.05 then loop_xfade = nil end
  local first_path = file_paths[1]
  if first_path and first_path ~= '' then
    local p13 = reaper.TrackFX_GetParamNormalized(track, fx_idx, 13)
    local p14 = reaper.TrackFX_GetParamNormalized(track, fx_idx, 14)
    local p23 = loop_on and reaper.TrackFX_GetParamNormalized(track, fx_idx, 23) or nil
    if p13 > 0 or p14 < 1.0 or loop_on then
      local src = reaper.PCM_Source_CreateFromFile(first_path)
      if src then
        local dur = reaper.GetMediaSourceLength(src, false)
        local sr  = reaper.GetMediaSourceSampleRate(src)
        reaper.PCM_Source_Destroy(src)
        if dur > 0 and sr > 0 then
          local total = math.floor(dur * sr + 0.5)
          if p13 > 0 then startpos = math.floor(p13 * total + 0.5) end
          if p14 < 1.0 then endpos = math.floor(p14 * total + 0.5) end
          if loop_on then
            -- Loop start (param 23) is a time in ms (0..30 s) counted from the
            -- sample start offset, not a fraction of the file.
            loopstart = math.min(total, (startpos or 0) + math.floor(p23 * LOOP_START_MAX_S * sr + 0.5))
            loopend   = endpos or total
          end
        end
      end
    end
  end

  local n = #file_paths
  if n <= 1 then
    return { {
      sample          = (file_paths[1] or ''),
      lokey           = lokey,
      hikey           = hikey,
      pitch_keycenter = pitch_keycenter,
      lovel           = lovel,
      hivel           = hivel,
      startpos        = startpos,
      endpos          = endpos,
      one_shot        = one_shot,
      round_robin     = round_robin,
      loopstart       = loopstart,
      loopend         = loopend,
      loop_xfade      = loop_xfade,
      extra           = extra,
    } }
  end

  -- Multiple files: reconstruct the uniform velocity split RS5k applies internally
  local range = hivel - lovel + 1
  local regions = {}
  for idx, path in ipairs(file_paths) do
    local vel_lo = lovel + math.floor((idx - 1) * range / n)
    local vel_hi = (idx == n) and hivel or (lovel + math.floor(idx * range / n) - 1)
    table.insert(regions, {
      sample          = path,
      lokey           = lokey,
      hikey           = hikey,
      pitch_keycenter = pitch_keycenter,
      lovel           = vel_lo,
      hivel           = vel_hi,
      startpos        = startpos,
      endpos          = endpos,
      one_shot        = one_shot,
      round_robin     = round_robin,
      loopstart       = loopstart,
      loopend         = loopend,
      loop_xfade      = loop_xfade,
      extra           = extra,
    })
  end
  return regions
end

-- ---------------------------------------------------------------------------
-- Collect all RS5k instances on a track, including those inside Containers.
-- Returns a flat list of region tables (as returned by read_rs5k).
-- ---------------------------------------------------------------------------
local function collect_regions_from_track(track)
  local regions = {}
  local fx_count = reaper.TrackFX_GetCount(track)

  for fx_idx = 0, fx_count - 1 do
    -- Check if this FX is a Container
    local _, cnt_str = reaper.TrackFX_GetNamedConfigParm(track, fx_idx, 'container_count')
    local container_count = tonumber(cnt_str)

    if container_count then
      -- It's a Container: iterate sub-FX
      for subitem = 1, container_count do
        local sub_addr = 0x2000000 + subitem * (fx_count + 1) + (fx_idx + 1)
        local new_regions = read_rs5k(track, sub_addr)
        if new_regions then
          for _, r in ipairs(new_regions) do table.insert(regions, r) end
        end
      end
    else
      -- Regular FX: check if it's RS5k
      local new_regions = read_rs5k(track, fx_idx)
      if new_regions then
        for _, r in ipairs(new_regions) do table.insert(regions, r) end
      end
    end
  end

  return regions
end

-- ---------------------------------------------------------------------------
-- Make a sample path relative to the SFZ output directory when possible.
-- Falls back to absolute path.
-- ---------------------------------------------------------------------------
local function make_relative_path(abs_sample, sfz_dir)
  -- Normalize separators to forward slash, split into path components.
  -- Works for any position of the SFZ relative to the sample (same folder,
  -- subfolder, parent folder, sibling folder) by walking up with '../'.
  -- Falls back to the absolute path only when the two paths share no root
  -- (e.g. different Windows drive letters).
  local norm_s = abs_sample:gsub('\\', '/')
  local norm_d = sfz_dir:gsub('\\', '/'):gsub('/+$', '')
  local function split(p)
    local t = {}
    for part in p:gmatch('[^/]+') do t[#t + 1] = part end
    return t
  end
  local s_parts, d_parts = split(norm_s), split(norm_d)
  local is_win = norm_s:match('^%a:') ~= nil
  local function same(a, b)
    if is_win then return a:lower() == b:lower() end
    return a == b
  end
  -- Different roots (drive letters / UNC vs local) → no relative path possible
  if #s_parts == 0 or #d_parts == 0 or not same(s_parts[1], d_parts[1])
     or (norm_s:sub(1, 1) == '/') ~= (norm_d:sub(1, 1) == '/') then
    return abs_sample
  end
  local common = 0
  while common < #d_parts and common < #s_parts - 1
        and same(s_parts[common + 1], d_parts[common + 1]) do
    common = common + 1
  end
  local rel = {}
  for _ = common + 1, #d_parts do rel[#rel + 1] = '..' end
  for i = common + 1, #s_parts do rel[#rel + 1] = s_parts[i] end
  return table.concat(rel, '/')
end

-- ---------------------------------------------------------------------------
-- Ask whether to copy referenced samples into a subfolder next to the SFZ
-- (named after the SFZ's own basename), and if so, copy them and return a
-- map of absolute source path -> new path to write in `sample=` (relative,
-- forward-slash, e.g. "besh/kick.wav"). Returns an empty table if declined.
-- Filename collisions across different source folders are disambiguated
-- with a numeric suffix.
-- ---------------------------------------------------------------------------
local function maybe_copy_samples(sfz_path, sfz_dir, sample_paths)
  local confirmed = reaper.MB(
    'Save copies of the sample files in a subfolder next to the SFZ?',
    'Save samples with SFZ', 4)
  if confirmed ~= 6 then return {} end

  local sub_name = sfz_path:match('([^/\\]+)%.sfz$') or sfz_path:match('([^/\\]+)$')
  local sub_dir = sfz_dir .. SEP .. sub_name
  reaper.RecursiveCreateDirectory(sub_dir, 0)

  local sample_map, used_names = {}, {}
  for _, path in ipairs(sample_paths) do
    if path ~= '' and not sample_map[path] then
      local base = path:match('[^/\\]+$') or path
      local dest_name = base
      local n = 2
      while used_names[dest_name] and used_names[dest_name] ~= path do
        local stem, ext = base:match('^(.*)(%.[^%.]+)$')
        dest_name = stem and (stem .. '_' .. n .. ext) or (base .. '_' .. n)
        n = n + 1
      end
      used_names[dest_name] = path

      local sf = io.open(path, 'rb')
      if sf then
        local data = sf:read('*a')
        sf:close()
        local df = io.open(sub_dir .. SEP .. dest_name, 'wb')
        if df then df:write(data); df:close() end
      end
      sample_map[path] = sub_name .. '/' .. dest_name
    end
  end
  return sample_map
end

-- ---------------------------------------------------------------------------
-- Format a single <region> block
-- ---------------------------------------------------------------------------
local function format_region(region, sfz_dir, sample_map)
  local lines = { '<region>' }

  local sample_path = region.sample
  if sample_map and sample_map[sample_path] then
    sample_path = sample_map[sample_path]
  elseif sfz_dir and sample_path ~= '' then
    sample_path = make_relative_path(sample_path, sfz_dir)
  end

  if sample_path ~= '' then
    table.insert(lines, string.format('sample=%s', sample_path))
  end

  table.insert(lines, string.format('lokey=%s hikey=%s',
    midi_to_note_name(region.lokey),
    midi_to_note_name(region.hikey)))

  table.insert(lines, string.format('pitch_keycenter=%s',
    midi_to_note_name(region.pitch_keycenter)))

  table.insert(lines, string.format('lovel=%d hivel=%d', region.lovel, region.hivel))

  if region.startpos and region.startpos > 0 then
    table.insert(lines, string.format('offset=%d', region.startpos))
  end
  if region.endpos and region.endpos > 0 then
    table.insert(lines, string.format('end=%d', region.endpos))
  end
  if region.one_shot then
    table.insert(lines, 'loop_mode=one_shot')
  elseif region.loopstart then
    table.insert(lines, 'loop_mode=loop_continuous')
    table.insert(lines, string.format('loop_start=%d', region.loopstart))
    table.insert(lines, string.format('loop_end=%d', region.loopend))
    if region.loop_xfade then
      table.insert(lines, 'loop_crossfade=' .. num(region.loop_xfade, 4))
    end
  end
  if region.extra then
    for _, k in ipairs(EXTRA_ORDER) do
      if region.extra[k] then table.insert(lines, k .. '=' .. region.extra[k]) end
    end
  end
  if region.seq_position then
    table.insert(lines, string.format('seq_position=%d', region.seq_position))
    table.insert(lines, string.format('seq_length=%d',   region.seq_length))
  end

  return table.concat(lines, '\n')
end

-- ---------------------------------------------------------------------------
-- Detect round-robin groups: regions sharing the exact same zone with
-- round_robin=true get seq_position / seq_length assigned.
-- Groups are iterated in order so the FX-chain order becomes the sequence.
-- ---------------------------------------------------------------------------
local function assign_rr_positions(groups)
  local zone_buckets = {}
  local bucket_order = {}
  for _, g in ipairs(groups) do
    for _, r in ipairs(g.regions) do
      if r.round_robin then
        local zk = r.lokey..'-'..r.hikey..'-'..r.lovel..'-'..r.hivel
        if not zone_buckets[zk] then
          zone_buckets[zk] = {}
          table.insert(bucket_order, zk)
        end
        table.insert(zone_buckets[zk], r)
      end
    end
  end
  for _, zk in ipairs(bucket_order) do
    local regs = zone_buckets[zk]
    if #regs > 1 then
      local n = #regs
      for i, r in ipairs(regs) do
        r.seq_position = i
        r.seq_length   = n
      end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Always merge all per-track regions into a single group, as if every
-- selected track's RS5k instances had been on one track — no per-track
-- <group> blocks in the output, regardless of any note/velocity overlap.
-- ---------------------------------------------------------------------------
local function flatten_groups(groups)
  if #groups <= 1 then return groups end

  local all_regions = {}
  for _, g in ipairs(groups) do
    for _, r in ipairs(g.regions) do
      table.insert(all_regions, r)
    end
  end

  return { { name = '', regions = all_regions } }
end

-- ---------------------------------------------------------------------------
-- Build the full SFZ text from a list of groups
-- groups = { { name=string, regions={...} }, ... }
-- ---------------------------------------------------------------------------
local function build_sfz(groups, sfz_dir, sample_map)
  local parts = {}
  table.insert(parts, '// Generated by rs5k_to_sfz.lua')
  table.insert(parts, '')

  local use_groups = #groups > 1

  for _, group in ipairs(groups) do
    if use_groups then
      table.insert(parts, string.format('<group> // %s', group.name))
    end
    for _, region in ipairs(group.regions) do
      table.insert(parts, format_region(region, sfz_dir, sample_map))
      table.insert(parts, '')
    end
  end

  return table.concat(parts, '\n')
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
local function main()
  -- Collect selected tracks (fall back to all tracks if none selected)
  local sel_count = reaper.CountSelectedTracks(0)
  local tracks = {}

  if sel_count > 0 then
    for i = 0, sel_count - 1 do
      table.insert(tracks, reaper.GetSelectedTrack(0, i))
    end
  else
    local total = reaper.GetNumTracks()
    if total == 0 then
      reaper.MB('No tracks found in project.', 'RS5k → SFZ Export', 0)
      return
    end
    for i = 0, total - 1 do
      table.insert(tracks, reaper.GetTrack(0, i))
    end
  end

  -- Collect groups from each track
  local groups = {}
  for _, track in ipairs(tracks) do
    local regions = collect_regions_from_track(track)
    if #regions > 0 then
      local _, track_name = reaper.GetTrackName(track)
      table.insert(groups, { name = track_name, regions = regions })
    end
  end

  if #groups == 0 then
    reaper.MB('No RS5k instances found on the selected track(s).', 'RS5k → SFZ Export', 0)
    return
  end

  assign_rr_positions(groups)
  groups = flatten_groups(groups)

  -- Ask where to save
  local ret, sfz_path
  if reaper.APIExists('JS_Dialog_BrowseForSaveFile') then
    local ok, path = reaper.JS_Dialog_BrowseForSaveFile(
      'Save SFZ file', '', 'export.sfz',
      'SFZ files (.sfz)\0*.sfz\0All files\0*.*\0')
    ret, sfz_path = (ok and path ~= ''), path
  else
    local ok, path = reaper.GetUserInputs('RS5k → SFZ Export', 1, 'Output path (.sfz):', '')
    ret, sfz_path = ok, path
  end
  if not ret or not sfz_path or sfz_path == '' then return end

  -- Ensure .sfz extension
  if not sfz_path:lower():match('%.sfz$') then
    sfz_path = sfz_path .. '.sfz'
  end

  -- Derive output directory for relative paths
  local sfz_dir = sfz_path:match('^(.*[/\\])') or './'
  sfz_dir = sfz_dir:gsub('[/\\]$', '')

  -- Optionally copy referenced samples into a subfolder next to the SFZ
  local sample_paths = {}
  do
    local seen = {}
    for _, g in ipairs(groups) do
      for _, r in ipairs(g.regions) do
        if r.sample ~= '' and not seen[r.sample] then
          seen[r.sample] = true
          table.insert(sample_paths, r.sample)
        end
      end
    end
  end
  local sample_map = maybe_copy_samples(sfz_path, sfz_dir, sample_paths)

  -- Generate and write
  local sfz_text = build_sfz(groups, sfz_dir, sample_map)

  local f = io.open(sfz_path, 'w')
  if not f then
    reaper.MB('Could not write file:\n' .. sfz_path, 'RS5k → SFZ Export', 0)
    return
  end
  f:write(sfz_text)
  f:close()

  local total_regions = 0
  for _, g in ipairs(groups) do total_regions = total_regions + #g.regions end

  reaper.MB(
    string.format('Exported %d group(s) and %d region(s).\n%s', #groups, total_regions, sfz_path),
    'RS5k → SFZ Export', 0
  )
end

main()
