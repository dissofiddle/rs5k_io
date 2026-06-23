-- @description Import SFZ file as ReaSamplOmatic5000 instances
-- @author Baldwin-disso
-- @version 0.1
-- @about
--   Parses a SFZ file and creates one RS5k instance per region on the selected track.
--   If the SFZ has multiple <group> sections, each group becomes an FX Container.
--   Supported opcodes: sample, lokey, hikey, pitch_keycenter, lovel, hivel, offset, end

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
  return sfz_dir .. '/' .. sample_path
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
  local lokey = note_name_to_midi(r1['lokey'] or r1['key'] or '0') or 0
  local hikey = note_name_to_midi(r1['hikey'] or r1['key'] or '127') or 127
  if r1['key'] then local k = note_name_to_midi(r1['key']) or 60; lokey, hikey = k, k end

  reaper.TrackFX_SetParamNormalized(track, rs5k, 3, lokey / 127)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 4, hikey / 127)

  local pitch_keycenter = note_name_to_midi(r1['pitch_keycenter'] or '') or lokey
  local function pitch_norm(note)
    return (math.max(-80, math.min(80, note - pitch_keycenter)) + 80) / 160
  end
  reaper.TrackFX_SetParamNormalized(track, rs5k, 5, pitch_norm(lokey))
  reaper.TrackFX_SetParamNormalized(track, rs5k, 6, pitch_norm(hikey))

  local lovel = tonumber(r1['lovel']) or 0
  local hivel = tonumber(regions[#regions]['hivel']) or 127
  reaper.TrackFX_SetParamNormalized(track, rs5k, 17, lovel / 127)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 18, hivel / 127)

  reaper.TrackFX_SetParamNormalized(track, rs5k, 2, 0.5) -- 0 dB, no velocity-gain sensitivity
  reaper.TrackFX_SetParamNormalized(track, rs5k, 9, 0)   -- attack
  reaper.TrackFX_SetParamNormalized(track, rs5k, 11, 1)  -- obey note-offs
  reaper.TrackFX_SetOpen(track, rs5k, false)

  -- Sample start/end offset from first region (all regions share the same note zone)
  local offset_smp = tonumber(r1['offset'])
  local end_smp    = tonumber(r1['end'])
  if (offset_smp and offset_smp > 0) or (end_smp and end_smp > 0) then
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
              reaper.TrackFX_SetParamNormalized(track, rs5k, 13, offset_smp / total)
            end
            if end_smp and end_smp > 0 then
              reaper.TrackFX_SetParamNormalized(track, rs5k, 14, end_smp / total)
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
  local lokey = note_name_to_midi(region['lokey'] or region['key'] or '0') or 0
  local hikey = note_name_to_midi(region['hikey'] or region['key'] or '127') or 127
  -- 'key' sets both lokey and hikey to a single note
  if region['key'] then
    local k = note_name_to_midi(region['key']) or 60
    lokey, hikey = k, k
  end
  reaper.TrackFX_SetParamNormalized(track, rs5k, 3, lokey / 127)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 4, hikey / 127)

  -- Velocity range (SFZ: 1-127; RS5k normalized)
  local lovel = tonumber(region['lovel']) or 0
  local hivel = tonumber(region['hivel']) or 127
  reaper.TrackFX_SetParamNormalized(track, rs5k, 17, lovel / 127)
  reaper.TrackFX_SetParamNormalized(track, rs5k, 18, hivel / 127)

  -- Pitch / root note
  -- RS5k param 5: pitch offset in semitones [-80, +80], normalized as (val+80)/160
  -- SFZ pitch_keycenter: the MIDI note at which the sample plays at original pitch.
  -- For a single-note zone (lokey==hikey==pitch_keycenter) pitch offset = 0.
  -- For a chromatic zone the offset is (pitch_keycenter - lokey) so that the
  -- sample sounds in tune when the played note equals pitch_keycenter.
  local pitch_keycenter = note_name_to_midi(region['pitch_keycenter'] or '') or lokey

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
  -- SFZ 'offset' and 'end' are in samples; convert via the file's total sample count.
  local offset_smp = tonumber(region['offset'])
  local end_smp    = tonumber(region['end'])
  if (offset_smp and offset_smp > 0) or (end_smp and end_smp and end_smp > 0) then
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
              reaper.TrackFX_SetParamNormalized(track, rs5k, 13, offset_smp / total)
            end
            if end_smp and end_smp > 0 then
              reaper.TrackFX_SetParamNormalized(track, rs5k, 14, end_smp / total)
            end
          end
        end
      end
    end
  end

  -- Default: obey note-offs on, attack = 0, gain min vel = -inf (one sample per region)
  reaper.TrackFX_SetParamNormalized(track, rs5k,  2, 0.5) -- 0 dB, no velocity-gain sensitivity
  reaper.TrackFX_SetParamNormalized(track, rs5k,  9, 0) -- attack 0
  reaper.TrackFX_SetParamNormalized(track, rs5k, 11, 1) -- obey note-offs
  reaper.TrackFX_SetOpen(track, rs5k, false)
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
      local lokey = note_name_to_midi(region['lokey'] or region['key'] or '0') or 0
      local hikey = note_name_to_midi(region['hikey'] or region['key'] or '127') or 127
      if region['key'] then local k = note_name_to_midi(region['key']) or 60; lokey, hikey = k, k end
      local zk = lokey .. '-' .. hikey
      if not zone_map[zk] then
        zone_map[zk] = { regions = {} }
        table.insert(zone_order, zk)
      end
      table.insert(zone_map[zk].regions, region)
    end

    for _, zk in ipairs(zone_order) do
      local zg = zone_map[zk]
      if #zg.regions > 1 then
        table.sort(zg.regions, function(a, b)
          return (tonumber(a['hivel']) or 127) < (tonumber(b['hivel']) or 127)
        end)
        local hivel_vals = {}
        for _, r in ipairs(zg.regions) do
          table.insert(hivel_vals, tonumber(r['hivel']) or 127)
        end
        if is_layer_mode(hivel_vals) or is_balanced(hivel_vals) then
          add_rs5k_filelist_from_regions(track, add_fx_fn, zg.regions, sfz_dir)
        else
          for _, region in ipairs(zg.regions) do
            add_rs5k_from_region(track, add_fx_fn, region, sfz_dir)
          end
        end
      else
        add_rs5k_from_region(track, add_fx_fn, zg.regions[1], sfz_dir)
      end
    end
  end

  reaper.Undo_EndBlock('Import SFZ as RS5k instances', -1)
  reaper.UpdateArrange()

  local total = 0
  for _, g in ipairs(groups) do total = total + #g.regions end
  reaper.MB(
    string.format('%d group(s), %d region(s) imported.', #groups, total),
    'SFZ Import', 0
  )
end

main()
