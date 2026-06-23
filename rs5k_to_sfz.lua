-- @description Export ReaSamplOmatic5000 instances as SFZ file
-- @author Baldwin-disso
-- @version 0.1
-- @about
--   Scans all selected tracks for RS5k (ReaSamplOmatic5000) instances and
--   writes a single SFZ file. Each track becomes a <group>. RS5k instances
--   inside FX Containers on the same track are also collected and grouped
--   under the same <group>.
--   Exported opcodes: sample, lokey, hikey, pitch_keycenter, lovel, hivel,
--                     offset (if non-zero), end (if non-zero)

for key in pairs(reaper) do _G[key] = reaper[key] end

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
  if tonumber(mode_str) == 1 then pitch_keycenter = lokey end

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

  -- Sample start/end: params 13 and 14, normalized fraction of total sample duration.
  -- Convert to integer sample counts using the first file's duration.
  local startpos, endpos = nil, nil
  local first_path = file_paths[1]
  if first_path and first_path ~= '' then
    local p13 = reaper.TrackFX_GetParamNormalized(track, fx_idx, 13)
    local p14 = reaper.TrackFX_GetParamNormalized(track, fx_idx, 14)
    if p13 > 0 or p14 < 1.0 then
      local src = reaper.PCM_Source_CreateFromFile(first_path)
      if src then
        local dur = reaper.GetMediaSourceLength(src, false)
        local sr  = reaper.GetMediaSourceSampleRate(src)
        reaper.PCM_Source_Destroy(src)
        if dur > 0 and sr > 0 then
          local total = math.floor(dur * sr + 0.5)
          if p13 > 0 then startpos = math.floor(p13 * total + 0.5) end
          if p14 < 1.0 then endpos = math.floor(p14 * total + 0.5) end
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
  -- Normalize separators to forward slash for comparison
  local norm_sample = abs_sample:gsub('\\', '/')
  local norm_dir    = sfz_dir:gsub('\\', '/'):gsub('/+$', '') .. '/'

  if norm_sample:sub(1, #norm_dir) == norm_dir then
    return norm_sample:sub(#norm_dir + 1)
  end
  return abs_sample -- can't make relative, use absolute
end

-- ---------------------------------------------------------------------------
-- Format a single <region> block
-- ---------------------------------------------------------------------------
local function format_region(region, sfz_dir)
  local lines = { '<region>' }

  local sample_path = region.sample
  if sfz_dir and sample_path ~= '' then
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

  return table.concat(lines, '\n')
end

-- ---------------------------------------------------------------------------
-- Build the full SFZ text from a list of groups
-- groups = { { name=string, regions={...} }, ... }
-- ---------------------------------------------------------------------------
local function build_sfz(groups, sfz_dir)
  local parts = {}
  table.insert(parts, '// Generated by rs5k_to_sfz.lua')
  table.insert(parts, '')

  local use_groups = #groups > 1

  for _, group in ipairs(groups) do
    if use_groups then
      table.insert(parts, string.format('<group> // %s', group.name))
    end
    for _, region in ipairs(group.regions) do
      table.insert(parts, format_region(region, sfz_dir))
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

  -- Generate and write
  local sfz_text = build_sfz(groups, sfz_dir)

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
