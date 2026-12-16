-- @description Import SFZ file as ReaSamplOmatic5000 instances
-- @author dissofiddle
-- @version 0.5
-- @about
--   Parses a SFZ file and creates one RS5k instance per region on the selected track.
--   If the SFZ has multiple <group> sections, each group becomes an FX Container.
--   Supported opcodes: sample, lokey, hikey, pitch_keycenter, lovel, hivel, offset, end,
--   loop_mode, loop_start/loop_end (legacy loopstart/loopend accepted too),
--   seq_position/seq_length (round-robin), loop_crossfade, volume, pan,
--   amp_veltrack (missing = SFZ default 100: full velocity sensitivity),
--   transpose, tune, pitch_keytrack (0 = "ignore note" mode), ampeg_attack,
--   ampeg_decay, ampeg_sustain, ampeg_release, polyphony, bend_up/bend_down.
--
--   seq_position/seq_length: regions sharing the same note and velocity zone
--   become separate RS5k instances chained with a probability of 1/N, 1/(N-1)…
--   1, round-robin mode on and "filter played notes" on.
--
--   loop_mode=loop_continuous or loop_sustain enables RS5k's loop (param 12) and sets
--   loop start (param 23). RS5k has no separate loop-end parameter — it reuses the
--   sample-end param (14), so loop_end overrides a plain 'end' opcode when loop is on.
--   RS5k can't distinguish loop_continuous from loop_sustain (a single on/off toggle),
--   so both map to the same behavior.

for key in pairs(reaper) do _G[key] = reaper[key] end

-- ---------------------------------------------------------------------------
-- Note name → MIDI number (e.g. "C4" → 60, "A#3" → 46)
-- ---------------------------------------------------------------------------
local NOTE_NAMES = { C=0, D=2, E=4, F=5, G=7, A=9, B=11 }

local function note_name_to_midi(s)
  s = s:match('^%s*(.-)%s*$') -- trim
  local letter, accidental, octave = s:match('^([A-Ga-g])([#b]?)(-?%d+)$')
  if not letter then return tonumber(s) end -- already a number string
  letter = letter:upper()
  local n = NOTE_NAMES[letter]
  if not n then return nil end
  if accidental == '#' then n = n + 1
  elseif accidental == 'b' then n = n - 1 end
  local oct = tonumber(octave)
  return (oct + 1) * 12 + n
end

-- ---------------------------------------------------------------------------
-- RS5k helpers
-- ---------------------------------------------------------------------------
local function is_rs5k(track, fx_idx)
  local ret, pname = reaper.TrackFX_GetParamName(track, fx_idx, 3)
  return ret and pname == 'Note range start'
end

local function clear_rs5k_instances(track)
  for fx = reaper.TrackFX_GetCount(track) - 1, 0, -1 do
    local _, cnt_str = reaper.TrackFX_GetNamedConfigParm(track, fx, 'container_count')
    local cnt = tonumber(cnt_str)
    if cnt then
      local has_rs5k = false
      local total_fx = reaper.TrackFX_GetCount(track)
      for sub = 1, cnt do
        local addr = 0x2000000 + sub * (total_fx + 1) + (fx + 1)
        if is_rs5k(track, addr) then has_rs5k = true; break end
      end
      if has_rs5k then reaper.TrackFX_Delete(track, fx) end
    elseif is_rs5k(track, fx) then
      reaper.TrackFX_Delete(track, fx)
    end
  end
end

-- ---------------------------------------------------------------------------
-- SFZ parser
-- Returns: list of groups, each group = { name=string, regions={ {opcode=val,...} } }
-- ---------------------------------------------------------------------------
local function parse_sfz(path)
  local f = io.open(path, 'r')
  if not f then return nil, 'Cannot open file: ' .. path end
  local content = f:read('*a')
  f:close()

  -- Strip // and /* */ comments
  content = content:gsub('//[^\n]*', '')
  content = content:gsub('/%*.-%*/', '')

  local groups = {}
  local current_section = nil  -- 'global', 'group', 'region'
  local global_opcodes = {}
  local current_group = nil
  local current_region = nil

  local function new_group()
    local g = { name = 'Group ' .. (#groups + 1), opcodes = {}, regions = {} }
    -- inherit global opcodes
    for k, v in pairs(global_opcodes) do g.opcodes[k] = v end
    return g
  end

  local function new_region(group)
    local r = {}
    -- inherit global then group opcodes
    for k, v in pairs(global_opcodes) do r[k] = v end
    if group then
      for k, v in pairs(group.opcodes) do r[k] = v end
    end
    return r
  end

  local function flush_region()
    if current_region and current_group then
      table.insert(current_group.regions, current_region)
    end
    current_region = nil
  end

  local function flush_group()
    flush_region()
    if current_group then
      table.insert(groups, current_group)
    end
    current_group = nil
  end

  -- Tokenise: split on <header> markers and key=value pairs
  for token in content:gmatch('%S+') do
    local header = token:match('^<(.-)>$')
    if header then
      header = header:lower()
      if header == 'global' then
        flush_group()
        current_section = 'global'
      elseif header == 'group' then
        flush_group()
        current_group = new_group()
        current_section = 'group'
      elseif header == 'region' then
        flush_region()
        if not current_group then
          current_group = new_group()
        end
        current_region = new_region(current_group)
        current_section = 'region'
      end
    else
      -- May be key=value (possibly "key=val ue" split across tokens)
      local key, val = token:match('^([%w_]+)=(.*)$')
      if key then
        key = key:lower()
        -- val might be empty string if value follows in next token(s),
        -- but for simple cases (no spaces in values) this works.
        -- For 'sample' we need to handle paths with spaces — handled below.
        if current_section == 'global' then
          global_opcodes[key] = val
        elseif current_section == 'group' and current_group then
          current_group.opcodes[key] = val
        elseif current_section == 'region' and current_region then
          current_region[key] = val
        end
      end
    end
  end
  flush_group()

  -- Second pass: re-parse for 'sample' values that contain spaces.
  -- We do a line-by-line pass specifically for the sample opcode.
  local function resolve_sample_paths()
    local lines = {}
    for line in (content .. '\n'):gmatch('([^\n]*)\n') do
      table.insert(lines, line)
    end
    -- We re-run a state-machine only for <region> sections to fix 'sample' paths
    local gsec = 'none'
    local gi, ri = 1, 0
    -- rebuild group/region indices
    local flat_regions = {}
    for _, g in ipairs(groups) do
      for _, reg in ipairs(g.regions) do
        table.insert(flat_regions, reg)
      end
    end
    local flat_idx = 0
    local cur_reg = nil
    for _, line in ipairs(lines) do
      local hdr = line:match('<(.-)>')
      if hdr then
        hdr = hdr:lower()
        if hdr == 'region' then
          flat_idx = flat_idx + 1
          cur_reg = flat_regions[flat_idx]
        elseif hdr == 'group' or hdr == 'global' then
          cur_reg = nil
        end
      end
      if cur_reg then
        -- look for sample=<rest of line>
        local sval = line:match('[Ss][Aa][Mm][Pp][Ll][Ee]%s*=%s*(.+)$')
        if sval then
          -- strip any trailing opcodes after the sample path
          -- sample paths end before the next opcode (word=)
          local clean = sval:match('^(.-)[%s]+[%w_]+=') or sval
          clean = clean:match('^%s*(.-)%s*$')
          cur_reg['sample'] = clean
        end
      end
    end
  end
  resolve_sample_paths()

  if #groups == 0 then
    return nil, 'No regions found in SFZ file'
  end
  return groups
end

-- ---------------------------------------------------------------------------
-- Resolve a sample path relative to the SFZ file location
-- ---------------------------------------------------------------------------
local function resolve_path(sfz_dir, sample_path)
  -- Normalize separators
  sample_path = sample_path:gsub('\\', '/')
  if sample_path:match('^[A-Za-z]:') or sample_path:match('^/') then
    return sample_path -- already absolute
  end
  -- Join, then collapse '.' and '..' components so RS5k gets a clean path
  -- (exports write '../' when the SFZ sits below the samples' folder).
  local joined = sfz_dir:gsub('\\', '/') .. '/' .. sample_path
  local lead = joined:match('^/') and '/' or ''
  local out = {}
  for part in joined:gmatch('[^/]+') do
    if part == '..' then
      if #out > 0 and out[#out] ~= '..' and not out[#out]:match('^%a:$') then
        table.remove(out)
      else
        out[#out + 1] = part
      end
    elseif part ~= '.' then
      out[#out + 1] = part
    end
  end
  return lead .. table.concat(out, '/')
end

-- ---------------------------------------------------------------------------
-- Velocity mode detection (mirrors multisamples_to_rs5k logic)
-- ---------------------------------------------------------------------------
local function is_layer_mode(vel_vals)
  for i, v in ipairs(vel_vals) do
    if v ~= i then return false end
  end
  return true
end

local function is_balanced(vel_vals)
  local n = #vel_vals
  if n <= 1 then return true end
  local tolerance = math.max(2, math.floor(127 / n / 4 + 0.5))
  for i, v in ipairs(vel_vals) do
    if math.abs(v - math.floor(i * 127 / n + 0.5)) > tolerance then return false end
  end
  return true
end

-- ---------------------------------------------------------------------------
-- Extra opcodes → RS5k parameters. Scales measured in REAPER 7.78 with
-- tests/tools/probe_rs5k_params.lua (see tests/tools/probe_output.txt):
--   volume (dB)            → param 0,  amplitude = 2*norm (0.5 = 0 dB, max +6 dB)
--   pan (-100..100)        → param 1,  0..1, 0.5 = centre
--   transpose + tune/100   → param 15, semitones = 160*norm - 80 (±80)
--   polyphony              → param 8,  voices = 1 + 63*norm (1..64)
--   ampeg_attack (s)       → param 9,  ms = 2000*norm (max 2 s)
--   ampeg_decay (s)        → param 24, ms = 10 + 14990*norm (10 ms..15 s)
--   ampeg_sustain (%)      → param 25, amplitude = 2*norm (100 % = 0 dB)
--   ampeg_release (s)      → param 10, ms = 2000*norm (max 2 s); longer
--                            releases use param 26 (max 4 s) with override 27
--   pitch_keytrack=0       → MODE 1 ("ignore note": same pitch on every key)
--   loop_crossfade (s)     → param 22, ms = 1000*norm (max 1 s)
-- Missing opcodes leave the RS5k values set by the importer untouched.
-- ---------------------------------------------------------------------------
local LOOP_START_MAX_S = 30

-- ---------------------------------------------------------------------------
-- Region ranges, with the inconsistencies of hand-written SFZ smoothed out
-- ---------------------------------------------------------------------------
-- Note range: key= sets both ends; inverted ranges are put back in order.
local function key_range(r)
  local lokey = note_name_to_midi(r['lokey'] or r['key'] or '0') or 0
  local hikey = note_name_to_midi(r['hikey'] or r['key'] or '127') or 127
  if r['key'] then local k = note_name_to_midi(r['key']) or 60; lokey, hikey = k, k end
  if lokey > hikey then lokey, hikey = hikey, lokey end
  return lokey, hikey
end

-- Root note: pitch_keycenter, else key= / a single-note zone, else SFZ's
-- default (60).
local function keycenter(r, lokey, hikey)
  local kc = note_name_to_midi(r['pitch_keycenter'] or '')
  if kc then return kc end
  if r['key'] or lokey == hikey then return lokey end
  return 60
end

-- Velocity range (SFZ 1..127), inverted ranges put back in order.
local function vel_range(r)
  local lovel = tonumber(r['lovel']) or 0
  local hivel = tonumber(r['hivel']) or 127
  if lovel > hivel then lovel, hivel = hivel, lovel end
  return lovel, hivel
end

-- A FILE list instance has one set of parameters for all its files, so
-- velocity layers are only merged when they differ by sample and velocity.
local FILELIST_FREE = { sample = true, lovel = true, hivel = true }
local function same_settings(regions)
  local ref = regions[1]
  for i = 2, #regions do
    local r = regions[i]
    for k, v in pairs(ref) do
      if not FILELIST_FREE[k] and r[k] ~= v then return false end
    end
    for k in pairs(r) do
      if not FILELIST_FREE[k] and ref[k] == nil then return false end
    end
  end
  return true
end

local function clamp01(x) return math.max(0, math.min(1, x)) end

-- Value used when a region has no amp_veltrack: the SFZ standard default
-- (full velocity sensitivity). rs5k_io exports always write the opcode.
local DEFAULT_AMP_VELTRACK = 100

-- Number of regions whose volume exceeded RS5k's +6 dB maximum (reported)
local volume_clipped = 0

local function apply_extra_opcodes(track, fx, region)
  local function set(i, v) reaper.TrackFX_SetParamNormalized(track, fx, i, clamp01(v)) end
  local n = function(k) return tonumber(region[k]) end

  -- Volume goes on the RS5k instance only (the track volume is not touched),
  -- so exports that folded each track's volume in keep their balance.
  if n('volume') then
    if n('volume') > 6.05 then volume_clipped = volume_clipped + 1 end
    set(0, (10 ^ (n('volume') / 20)) / 2)
  end
  if n('pan') then set(1, (n('pan') + 100) / 200) end

  -- amp_veltrack (-100..100) → param 2 "Gain for minimum velocity":
  -- amplitude at the lowest velocity = 1 - veltrack/100 (100 → -inf,
  -- 0 → 0 dB, -100 → +6 dB). A missing opcode means SFZ's default.
  local veltrack = n('amp_veltrack') or DEFAULT_AMP_VELTRACK
  veltrack = math.max(-100, math.min(100, veltrack))
  set(2, (1 - veltrack / 100) / 2)

  if n('transpose') or n('tune') then
    local semis = (n('transpose') or 0) + (n('tune') or 0) / 100
    set(15, (math.max(-80, math.min(80, semis)) + 80) / 160)
  end

  -- Pitchbend range: RS5k has one symmetric range (param 16, 0..12
  -- semitones); take the larger of bend_up / |bend_down| (cents).
  if n('bend_up') or n('bend_down') then
    local cents = math.max(math.abs(n('bend_up') or 0), math.abs(n('bend_down') or 0))
    set(16, math.min(1200, cents) / 1200)
  end

  if n('polyphony') then set(8, (math.max(1, math.min(64, n('polyphony'))) - 1) / 63) end
  if n('ampeg_attack') then set(9, n('ampeg_attack') * 1000 / 2000) end
  if n('ampeg_decay') then
    set(24, (n('ampeg_decay') * 1000 - 10) / 14990)
  elseif n('ampeg_sustain') then
    set(24, 0) -- SFZ's default decay is 0: shortest RS5k decay (10 ms)
  end
  if n('ampeg_sustain') then set(25, math.max(0, math.min(100, n('ampeg_sustain'))) / 100 / 2) end

  local rel = n('ampeg_release')
  if rel then
    if rel <= 2 then
      set(10, rel * 1000 / 2000)
      set(27, 0)
    else
      set(10, 1)
      set(26, rel * 1000 / 4000)
      set(27, 1)
    end
  end

  if n('pitch_keytrack') == 0 then
    reaper.TrackFX_SetNamedConfigParm(track, fx, 'MODE', 1)
  end

  if n('loop_crossfade') then set(22, n('loop_crossfade')) end
end

-- ---------------------------------------------------------------------------
-- Add multiple regions sharing the same note zone as a single FILE list RS5k
-- ---------------------------------------------------------------------------
local function add_rs5k_filelist_from_regions(track, add_fx_fn, regions, sfz_dir)
  local rs5k = add_fx_fn('ReaSamplOmatic5000 (Cockos)')
  if rs5k < 0 then return end

  for i, region in ipairs(regions) do
    local sample = region['sample']
    if sample then
      reaper.TrackFX_SetNamedConfigParm(track, rs5k, 'FILE' .. (i-1), resolve_path(sfz_dir, sample))
    end
  end
  reaper.TrackFX_SetNamedConfigParm(track, rs5k, 'DONE', '')
  reaper.TrackFX_SetNamedConfigParm(track, rs5k, 'MODE', 2)

  local r1 = regions[1]
  local lokey, hikey = key_range(r1)

  reaper.TrackFX_SetParamNormalized(track, rs5k, 3, lokey / 127)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 4, hikey / 127)

  local pitch_keycenter = keycenter(r1, lokey, hikey)
  local function pitch_norm(note)
    return (math.max(-80, math.min(80, note - pitch_keycenter)) + 80) / 160
  end
  reaper.TrackFX_SetParamNormalized(track, rs5k, 5, pitch_norm(lokey))
  reaper.TrackFX_SetParamNormalized(track, rs5k, 6, pitch_norm(hikey))

  local lovel = vel_range(r1)
  local _, hivel = vel_range(regions[#regions])
  reaper.TrackFX_SetParamNormalized(track, rs5k, 17, lovel / 127)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 18, hivel / 127)

  local loop_mode = (r1['loop_mode'] or ''):lower()
  local one_shot  = loop_mode == 'one_shot'
  -- RS5k's loop (param 12) only has an effect when note-offs are obeyed (its own
  -- label says "Loop (requires note-offs)"), so one_shot and loop are mutually
  -- exclusive here.
  local is_loop = (not one_shot) and (loop_mode == 'loop_continuous' or loop_mode == 'loop_sustain')
  reaper.TrackFX_SetParamNormalized(track, rs5k, 2, 0.5) -- 0 dB, no velocity-gain sensitivity
  reaper.TrackFX_SetParamNormalized(track, rs5k, 9, 0)   -- attack
  reaper.TrackFX_SetParamNormalized(track, rs5k, 11, one_shot and 0 or 1)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 12, is_loop and 1 or 0)
  apply_extra_opcodes(track, rs5k, r1)
  reaper.TrackFX_SetOpen(track, rs5k, false)

  -- Sample start/end offset from first region (all regions share the same note zone).
  -- RS5k has no separate loop-end param — it reuses the sample-end param (14) as the
  -- loop boundary, so loop_end (when loop is active) takes priority over a plain
  -- 'end' opcode. Loop start is param 23, same normalized-fraction-of-duration scale
  -- as params 13/14 (assumed from the param naming/UI parallel with "Sample start
  -- offset" — not independently re-verified against a non-zero value in real REAPER).
  local offset_smp     = tonumber(r1['offset'])
  local end_smp         = tonumber(r1['end'])
  local loop_start_smp = is_loop and tonumber(r1['loop_start'] or r1['loopstart']) or nil
  local loop_end_smp     = is_loop and tonumber(r1['loop_end']   or r1['loopend'])   or nil
  -- Inverted loop points: put back in order
  if loop_start_smp and loop_end_smp and loop_end_smp < loop_start_smp then
    loop_start_smp, loop_end_smp = loop_end_smp, loop_start_smp
  end
  if loop_end_smp then end_smp = loop_end_smp end
  -- An end before the start would make RS5k play backwards: ignore it
  if end_smp and offset_smp and end_smp <= offset_smp then end_smp = nil end

  if (offset_smp and offset_smp > 0) or (end_smp and end_smp > 0) or loop_start_smp then
    local sample = r1['sample']
    local abs_path = sample and resolve_path(sfz_dir, sample) or ''
    if abs_path ~= '' then
      local src = reaper.PCM_Source_CreateFromFile(abs_path)
      if src then
        local dur = reaper.GetMediaSourceLength(src, false)
        local sr  = reaper.GetMediaSourceSampleRate(src)
        reaper.PCM_Source_Destroy(src)
        if dur > 0 and sr > 0 then
          local total = math.floor(dur * sr + 0.5)
          if total > 0 then
            if offset_smp and offset_smp > 0 then
              reaper.TrackFX_SetParamNormalized(track, rs5k, 13, clamp01(offset_smp / total))
            end
            if end_smp and end_smp > 0 then
              reaper.TrackFX_SetParamNormalized(track, rs5k, 14, clamp01(end_smp / total))
            end
            if loop_start_smp then
              -- Param 23 is a time (0..30 s) counted from the sample start offset
              local rel = math.max(0, loop_start_smp - (offset_smp or 0))
              reaper.TrackFX_SetParamNormalized(track, rs5k, 23,
                clamp01(rel / sr / LOOP_START_MAX_S))
            end
          end
        end
      end
    end
  end

  if r1['sample'] then
    local fname = resolve_path(sfz_dir, r1['sample']):match('[/\\]([^/\\]+)$') or r1['sample']
    reaper.TrackFX_SetNamedConfigParm(track, rs5k, 'renamed_name', fname:gsub('%.[^%.]+$', ''))
  end
end

-- ---------------------------------------------------------------------------
-- Add a RS5k instance and configure it from a region table
-- track       : REAPER track pointer
-- fx_chain_fn : function(name) → returns fx index (handles plain track or container)
-- region      : table of SFZ opcodes
-- sfz_dir     : directory of SFZ for relative path resolution
-- ---------------------------------------------------------------------------
local function add_rs5k_from_region(track, add_fx_fn, region, sfz_dir)
  local rs5k = add_fx_fn('ReaSamplOmatic5000 (Cockos)')
  if rs5k < 0 then
    return
  end

  -- Sample file
  local sample = region['sample']
  if sample then
    local abs_path = resolve_path(sfz_dir, sample)
    reaper.TrackFX_SetNamedConfigParm(track, rs5k, 'FILE0', abs_path)
    reaper.TrackFX_SetNamedConfigParm(track, rs5k, 'DONE',  '')
    reaper.TrackFX_SetNamedConfigParm(track, rs5k, 'MODE',  2)  -- 2 = semitone shifted
    -- Name the instance after the filename
    local fname = abs_path:match('[/\\]([^/\\]+)$') or abs_path
    fname = fname:gsub('%.[^%.]+$', '') -- strip extension
    reaper.TrackFX_SetNamedConfigParm(track, rs5k, 'renamed_name', fname)
  end

  -- Note range
  local lokey, hikey = key_range(region)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 3, lokey / 127)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 4, hikey / 127)

  -- Velocity range (SFZ: 1-127; RS5k normalized)
  local lovel, hivel = vel_range(region)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 17, lovel / 127)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 18, hivel / 127)

  -- Pitch / root note
  -- RS5k param 5: pitch offset in semitones [-80, +80], normalized as (val+80)/160
  -- SFZ pitch_keycenter: the MIDI note at which the sample plays at original pitch.
  -- For a single-note zone (lokey==hikey==pitch_keycenter) pitch offset = 0.
  -- For a chromatic zone the offset is (pitch_keycenter - lokey) so that the
  -- sample sounds in tune when the played note equals pitch_keycenter.
  local pitch_keycenter = keycenter(region, lokey, hikey)

  -- Param 7 = MIDI channel filter → do not touch.

  -- Pitch "semitone shifted" :
  -- param 5 = pitch quand on joue lokey, param 6 = pitch quand on joue hikey.
  -- RS5k interpole entre les deux → la note sonne juste sur toute la zone.
  local function pitch_norm(note)
    local semi = math.max(-80, math.min(80, note - pitch_keycenter))
    return (semi + 80) / 160
  end
  reaper.TrackFX_SetParamNormalized(track, rs5k, 5, pitch_norm(lokey))
  reaper.TrackFX_SetParamNormalized(track, rs5k, 6, pitch_norm(hikey))

  -- Sample start/end offsets: params 13 and 14, normalized fraction of sample duration.
  -- SFZ 'offset'/'end' are in samples; convert via the file's total sample count.
  -- RS5k has no separate loop-end param — it reuses the sample-end param (14) as the
  -- loop boundary, so loop_end (when loop is active) takes priority over a plain
  -- 'end' opcode. Loop start is param 23, same normalized-fraction-of-duration scale
  -- as params 13/14 (assumed from the param naming/UI parallel with "Sample start
  -- offset" — not independently re-verified against a non-zero value in real REAPER).
  local loop_mode = (region['loop_mode'] or ''):lower()
  local one_shot  = loop_mode == 'one_shot'
  -- RS5k's loop (param 12) only has an effect when note-offs are obeyed (its own
  -- label says "Loop (requires note-offs)"), so one_shot and loop are mutually
  -- exclusive here.
  local is_loop = (not one_shot) and (loop_mode == 'loop_continuous' or loop_mode == 'loop_sustain')

  local offset_smp     = tonumber(region['offset'])
  local end_smp         = tonumber(region['end'])
  local loop_start_smp = is_loop and tonumber(region['loop_start'] or region['loopstart']) or nil
  local loop_end_smp     = is_loop and tonumber(region['loop_end']   or region['loopend'])   or nil
  -- Inverted loop points: put back in order
  if loop_start_smp and loop_end_smp and loop_end_smp < loop_start_smp then
    loop_start_smp, loop_end_smp = loop_end_smp, loop_start_smp
  end
  if loop_end_smp then end_smp = loop_end_smp end
  -- An end before the start would make RS5k play backwards: ignore it
  if end_smp and offset_smp and end_smp <= offset_smp then end_smp = nil end

  if (offset_smp and offset_smp > 0) or (end_smp and end_smp > 0) or loop_start_smp then
    local sample = region['sample']
    local abs_path = sample and resolve_path(sfz_dir, sample) or ''
    if abs_path ~= '' then
      local src = reaper.PCM_Source_CreateFromFile(abs_path)
      if src then
        local dur = reaper.GetMediaSourceLength(src, false)
        local sr  = reaper.GetMediaSourceSampleRate(src)
        reaper.PCM_Source_Destroy(src)
        if dur > 0 and sr > 0 then
          local total = math.floor(dur * sr + 0.5)
          if total > 0 then
            if offset_smp and offset_smp > 0 then
              reaper.TrackFX_SetParamNormalized(track, rs5k, 13, clamp01(offset_smp / total))
            end
            if end_smp and end_smp > 0 then
              reaper.TrackFX_SetParamNormalized(track, rs5k, 14, clamp01(end_smp / total))
            end
            if loop_start_smp then
              -- Param 23 is a time (0..30 s) counted from the sample start offset
              local rel = math.max(0, loop_start_smp - (offset_smp or 0))
              reaper.TrackFX_SetParamNormalized(track, rs5k, 23,
                clamp01(rel / sr / LOOP_START_MAX_S))
            end
          end
        end
      end
    end
  end

  reaper.TrackFX_SetParamNormalized(track, rs5k,  2, 0.5) -- 0 dB, no velocity-gain sensitivity
  reaper.TrackFX_SetParamNormalized(track, rs5k,  9, 0)   -- attack 0
  reaper.TrackFX_SetParamNormalized(track, rs5k, 11, one_shot and 0 or 1)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 12, is_loop and 1 or 0)
  apply_extra_opcodes(track, rs5k, region)
  reaper.TrackFX_SetOpen(track, rs5k, false)
  return rs5k
end

-- ---------------------------------------------------------------------------
-- Build an adder function that places RS5k directly on the track
-- ---------------------------------------------------------------------------
local function make_track_adder(track)
  return function(name)
    return reaper.TrackFX_AddByName(track, name, false, -1)
  end
end

-- ---------------------------------------------------------------------------
-- Build an adder function that places RS5k inside a Container FX
-- container_idx : 0-based index of the Container on the track
-- ---------------------------------------------------------------------------
local function make_container_adder(track, container_idx)
  return function(name)
    -- Add to track temporarily
    local tmp = reaper.TrackFX_AddByName(track, name, false, -1)
    if tmp < 0 then return -1 end
    -- Compute destination address inside container
    local _, cnt_str = reaper.TrackFX_GetNamedConfigParm(track, container_idx, 'container_count')
    local cnt = tonumber(cnt_str) or 0
    local subitem = cnt + 1
    local total_fx = reaper.TrackFX_GetCount(track)
    local dest = 0x2000000 + subitem * (total_fx + 1) + (container_idx + 1)
    reaper.TrackFX_CopyToTrack(track, tmp, track, dest, true) -- true = move
    -- Recompute address after the move (total_fx may have changed)
    total_fx = reaper.TrackFX_GetCount(track)
    local final_addr = 0x2000000 + subitem * (total_fx + 1) + (container_idx + 1)
    return final_addr
  end
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
local function main()
  local track = reaper.GetSelectedTrack(0, 0)
  if not track then
    reaper.MB('Please select a track first.', 'SFZ Import', 0)
    return
  end

  -- File picker
  local ret, sfz_path = reaper.GetUserFileNameForRead('', 'Select SFZ file', 'sfz')
  if not ret then return end

  -- Derive directory for relative path resolution
  local sfz_dir = sfz_path:match('^(.*[/\\])') or './'
  sfz_dir = sfz_dir:gsub('[/\\]$', '') -- remove trailing slash

  -- Parse
  local groups, err = parse_sfz(sfz_path)
  if not groups then
    reaper.MB('SFZ parse error:\n' .. (err or 'unknown'), 'SFZ Import', 0)
    return
  end

  reaper.Undo_BeginBlock()
  clear_rs5k_instances(track)

  local use_containers = #groups > 1

  for _, group in ipairs(groups) do
    local add_fx_fn

    if use_containers then
      local ci = reaper.TrackFX_AddByName(track, 'Container', false, -1000)
      if ci < 0 then
        add_fx_fn = make_track_adder(track)
      else
        reaper.TrackFX_SetNamedConfigParm(track, ci, 'renamed_name', group.name)
        reaper.TrackFX_SetOpen(track, ci, false)
        add_fx_fn = make_container_adder(track, ci)
      end
    else
      add_fx_fn = make_track_adder(track)
    end

    -- Group regions by note zone to detect FILE list opportunities
    local zone_map, zone_order = {}, {}
    for _, region in ipairs(group.regions) do
      local lokey, hikey = key_range(region)
      local zk = lokey .. '-' .. hikey
      if not zone_map[zk] then
        zone_map[zk] = { regions = {} }
        table.insert(zone_order, zk)
      end
      table.insert(zone_map[zk].regions, region)
    end

    for _, zk in ipairs(zone_order) do
      local zg = zone_map[zk]

      -- Sub-group by exact velocity range first: round-robin only ties
      -- together regions that share lovel/hivel (same zone), exactly as
      -- assign_rr_positions grouped them on export. Grouping by note alone
      -- would merge independent round-robin chains from different velocity
      -- layers (each restarting seq_position at 1) into one bogus chain.
      local vel_buckets, vel_order = {}, {}
      for _, r in ipairs(zg.regions) do
        local vk = (r['lovel'] or '0') .. '-' .. (r['hivel'] or '127')
        if not vel_buckets[vk] then vel_buckets[vk] = {}; table.insert(vel_order, vk) end
        table.insert(vel_buckets[vk], r)
      end

      -- Non-round-robin buckets fall through to the note-wide FILE-list /
      -- individual-region logic below, same as before.
      local singles = {}
      for _, vk in ipairs(vel_order) do
        local bucket = vel_buckets[vk]
        local bucket_rr = false
        for _, r in ipairs(bucket) do
          if r['seq_position'] then bucket_rr = true; break end
        end

        if bucket_rr and #bucket > 1 then
          table.sort(bucket, function(a, b)
            return (tonumber(a['seq_position']) or 999) < (tonumber(b['seq_position']) or 999)
          end)
          local n = #bucket
          for i, region in ipairs(bucket) do
            local rs5k_idx = add_rs5k_from_region(track, add_fx_fn, region, sfz_dir)
            if rs5k_idx and rs5k_idx >= 0 then
              reaper.TrackFX_SetParamNormalized(track, rs5k_idx, 19, 1 / (n - i + 1))
              reaper.TrackFX_SetParamNormalized(track, rs5k_idx, 20, 1)
              reaper.TrackFX_SetParamNormalized(track, rs5k_idx, 21, 1)
            end
          end
        else
          for _, r in ipairs(bucket) do table.insert(singles, r) end
        end
      end

      if #singles > 1 then
        table.sort(singles, function(a, b)
          return (tonumber(a['hivel']) or 127) < (tonumber(b['hivel']) or 127)
        end)
        local hivel_vals = {}
        for _, r in ipairs(singles) do
          table.insert(hivel_vals, tonumber(r['hivel']) or 127)
        end
        if (is_layer_mode(hivel_vals) or is_balanced(hivel_vals)) and same_settings(singles) then
          add_rs5k_filelist_from_regions(track, add_fx_fn, singles, sfz_dir)
        else
          for _, region in ipairs(singles) do
            add_rs5k_from_region(track, add_fx_fn, region, sfz_dir)
          end
        end
      elseif #singles == 1 then
        add_rs5k_from_region(track, add_fx_fn, singles[1], sfz_dir)
      end
    end
  end

  reaper.Undo_EndBlock('Import SFZ as RS5k instances', -1)
  reaper.UpdateArrange()

  local total = 0
  for _, g in ipairs(groups) do total = total + #g.regions end
  local msg = string.format('%d group(s), %d region(s) imported.', #groups, total)
  if volume_clipped > 0 then
    msg = msg .. string.format('\n%d region(s) had a volume above +6 dB (RS5k maximum): set to +6 dB.',
      volume_clipped)
  end
  reaper.MB(msg, 'SFZ Import', 0)
end

main()
