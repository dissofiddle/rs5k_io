-- @description Map a drum kit folder to ReaSamplOmatic5000 instances
-- @author Baldwin-disso
-- @version 0.2
-- @about
--   Scans a folder for drum samples, detects instrument type from filenames,
--   and creates one RS5k instance per MIDI note with velocity layers loaded
--   as a FILE list (RS5k distributes them evenly across velocity).
--   Multiple samples of the same type spread across multiple MIDI notes if
--   the mapping defines several (e.g. snare → 38, 40).
--
--   Any existing RS5k instances on the selected track are removed first.

for key in pairs(reaper) do _G[key] = reaper[key] end

local IS_WIN = reaper.GetOS():find('Win') ~= nil
local SEP    = IS_WIN and '\\' or '/'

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
-- Drum mapping: { keywords={…}, notes={…} }
--   keywords : words searched in filename (case-insensitive, word boundary)
--   notes    : target MIDI notes — if multiple, samples are distributed evenly
--   Order matters: first match wins → put specific entries BEFORE generic ones
--                  (e.g. pedalhh before hihat/hh)
-- ---------------------------------------------------------------------------
local DRUM_MAPPING = {
  { keywords = {'kick', 'bassdrum', 'bass drum', 'bd'}, notes = {36} },
  { keywords = {'sidestick', 'rimshot', 'rim shot', 'rim'},  notes = {37} },
  { keywords = {'snare', 'snr', 'sd'},                       notes = {38, 40} },
  { keywords = {'clap', 'snap'},                             notes = {39} },
  { keywords = {'pedalhh', 'pedal hh', 'pedal hat', 'phh'}, notes = {44} },
  { keywords = {'openhh', 'open hh', 'open hat', 'ohh'},    notes = {46} },
  { keywords = {'hihat', 'hi-hat', 'hi hat', 'hh', 'chh', 'closedhh'}, notes = {42} },
  { keywords = {'crash', 'china', 'splash'},                 notes = {49, 57} },
  { keywords = {'ridebell', 'ride bell', 'ride'},            notes = {51} },
  { keywords = {'cowbell', 'bell'},                          notes = {56} },
  { keywords = {'tom'},                                      notes = {41, 43, 45, 47, 48, 50} },
  { keywords = {'shaker'},                                   notes = {58} },
  { keywords = {'tambourine', 'tamb'},                       notes = {54} },
  { keywords = {'perc'},                                     notes = {60, 62} },
}

-- ---------------------------------------------------------------------------
-- Escape a string for use as a Lua pattern
-- ---------------------------------------------------------------------------
local function pat_escape(s)
  return s:gsub('([%^%$%(%)%%%.%[%]%*%+%-%?])', '%%%1')
end

-- ---------------------------------------------------------------------------
-- Case-insensitive word-boundary match of keyword in filename stem.
-- Also handles separator normalization: open_hh / open-hh / openhh all match
-- keyword "openhh" or "open hh".
-- ---------------------------------------------------------------------------
local function matches_keyword(stem, keyword)
  local s = stem:lower()
  local k = pat_escape(keyword:lower())
  -- Standard word-boundary patterns
  if s:match('%f[%w]' .. k .. '%f[^%w]') then return true end
  if s:match('^'      .. k .. '%f[^%w]') then return true end
  if s:match('%f[%w]' .. k .. '$')        then return true end
  if s == k                               then return true end
  -- Separator-normalized: split stem into alphanum words, check contiguous joins
  local words, k_norm = {}, keyword:lower():gsub('[^%a%d]', '')
  for w in s:gmatch('[%a%d]+') do words[#words+1] = w end
  for i = 1, #words do
    local joined = ''
    for j = i, #words do
      joined = joined .. words[j]
      if joined == k_norm then return true end
      if #joined >= #k_norm then break end
    end
  end
  return false
end

-- ---------------------------------------------------------------------------
-- Detect which DRUM_MAPPING entry matches a filename stem
-- ---------------------------------------------------------------------------
local function detect_category(stem)
  for _, entry in ipairs(DRUM_MAPPING) do
    for _, kw in ipairs(entry.keywords) do
      if matches_keyword(stem, kw) then return entry end
    end
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- Sort sample paths: by trailing integer in stem, then alphabetically
-- ---------------------------------------------------------------------------
local function sort_samples(paths)
  local function trailing_num(p)
    local stem = (p:match('[^/\\]+$') or p):gsub('%.[^%.]+$', '')
    return tonumber(stem:match('%d+$'))
  end
  table.sort(paths, function(a, b)
    local na, nb = trailing_num(a), trailing_num(b)
    if na and nb then return na < nb end
    if na        then return true    end
    if nb        then return false   end
    return (a:match('[^/\\]+$') or a):lower() < (b:match('[^/\\]+$') or b):lower()
  end)
end

-- ---------------------------------------------------------------------------
-- Distribute N items across M buckets as evenly as possible
-- ---------------------------------------------------------------------------
local function distribute(items, m)
  local n = #items
  if n == 0 or m <= 0 then return {} end
  m = math.min(m, n)
  local base  = math.floor(n / m)
  local extra = n % m
  local result, idx = {}, 1
  for i = 1, m do
    local count = base + (i <= extra and 1 or 0)
    if count > 0 then
      local chunk = {}
      for j = 1, count do chunk[j] = items[idx]; idx = idx + 1 end
      result[#result + 1] = { note = nil, files = chunk }
    end
  end
  return result
end

-- ---------------------------------------------------------------------------
-- Read a key from a [section] in reaper.ini
-- ---------------------------------------------------------------------------
local function read_reaper_ini(section, key)
  local f = io.open(reaper.GetResourcePath() .. '/reaper.ini', 'r')
  if not f then return '' end
  local in_sect = false
  for line in f:lines() do
    local s = line:match('^%[(.-)%]$')
    if s then in_sect = (s == section) end
    if in_sect then
      local v = line:match('^' .. key .. '=(.-)%s*$')
      if v then f:close(); return v end
    end
  end
  f:close()
  return ''
end

local function default_folder()
  local saved = reaper.GetExtState('rs5k_automap', 'last_folder')
  if saved ~= '' then return saved end
  return read_reaper_ini('reaper_sexplorer', 'lastdir')
end

-- ---------------------------------------------------------------------------
-- Scan a folder for audio files (non-recursive)
-- ---------------------------------------------------------------------------
local AUDIO_EXT = { wav=1, wave=1, aif=1, aiff=1, flac=1, ogg=1, mp3=1 }

local function scan_folder(folder)
  local files, i = {}, 0
  while true do
    local name = reaper.EnumerateFiles(folder, i)
    if not name then break end
    local ext = name:match('%.([^%.]+)$')
    if ext and AUDIO_EXT[ext:lower()] then
      files[#files + 1] = folder .. SEP .. name
    end
    i = i + 1
  end
  return files
end

-- ---------------------------------------------------------------------------
-- Get current folder from the Media Explorer address bar
-- ---------------------------------------------------------------------------
local function get_media_explorer_folder()
  if not reaper.APIExists('JS_Window_Find') then return nil end
  local hwnd
  local titles = { reaper.JS_Localize('Media Explorer', 'common'), 'Media Explorer' }
  for _, t in ipairs(titles) do
    if t and t ~= '' then
      hwnd = reaper.JS_Window_Find(t, true) or reaper.JS_Window_Find(t, false)
      if hwnd then break end
    end
  end
  if not hwnd then return nil end

  local function win_text(h)
    local _, t = reaper.JS_Window_GetTitle(h, '', 4096)
    return t or ''
  end
  local function is_path(s)
    return s ~= '' and (s:match('^/') or s:match('^%a:[/\\]') or s:match('^\\\\') or s:match('^~/'))
  end

  if reaper.APIExists('JS_Window_EnumChild') then
    local _, csv = reaper.JS_Window_EnumChild(hwnd)
    if csv and csv ~= '' then
      for token in csv:gmatch('[^,]+') do
        local h = tonumber(token)
        if h and h ~= 0 then
          local text = win_text(h)
          if is_path(text) then return text:gsub('[/\\]$', '') end
        end
      end
    end
  end

  for _, id in ipairs({ 1002, 1001, 1003, 1004, 1005, 1010, 100, 101, 200 }) do
    local child = reaper.JS_Window_FindChildByID(hwnd, id)
    if child then
      local text = win_text(child)
      if is_path(text) then return text:gsub('[/\\]$', '') end
      local sub = reaper.JS_Window_FindChildByID(child, 1001)
      if sub then
        text = win_text(sub)
        if is_path(text) then return text:gsub('[/\\]$', '') end
      end
    end
  end

  return nil
end

-- ---------------------------------------------------------------------------
-- Create one RS5k instance for a drum sound
-- ---------------------------------------------------------------------------
local function add_rs5k_drum(track, midi_note, file_paths, name)
  local fx = reaper.TrackFX_AddByName(track, 'ReaSamplOmatic5000 (Cockos)', false, -1)
  if fx < 0 then return end

  for i, path in ipairs(file_paths) do
    reaper.TrackFX_SetNamedConfigParm(track, fx, 'FILE' .. (i - 1), path)
  end
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'DONE',         '')
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'MODE',          2)
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'renamed_name', name)

  local note_norm = midi_note / 127
  -- Multiple samples in one RS5k = RS5k handles velocity by sample switching,
  reaper.TrackFX_SetParamNormalized(track, fx,  2, 0.5)  -- 0 dB, no velocity-gain sensitivity
  reaper.TrackFX_SetParamNormalized(track, fx,  3, note_norm)
  reaper.TrackFX_SetParamNormalized(track, fx,  4, note_norm)
  reaper.TrackFX_SetParamNormalized(track, fx,  5, 0.5)        -- no pitch shift
  reaper.TrackFX_SetParamNormalized(track, fx,  6, 0.5)
  -- param 7 = MIDI channel filter → do not touch
  reaper.TrackFX_SetParamNormalized(track, fx,  9, 0)
  reaper.TrackFX_SetParamNormalized(track, fx, 11, 1)
  reaper.TrackFX_SetParamNormalized(track, fx, 17, 0)
  reaper.TrackFX_SetParamNormalized(track, fx, 18, 1)
  reaper.TrackFX_SetOpen(track, fx, false)
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
local function main()
  local track = reaper.GetSelectedTrack(0, 0)
  if not track then
    reaper.MB('Select a track first.', 'Drumsamples → RS5k', 0)
    return
  end

  -- Determine folder
  local folder = get_media_explorer_folder()

  if not folder then
    local ret, folder_input = reaper.GetUserInputs(
      'Drumsamples → RS5k', 1, 'Drum kit folder path:,extrawidth=500', default_folder())
    if not ret or folder_input == '' then return end
    folder = folder_input:match('^%s*(.-)%s*$')
  end

  folder = folder:gsub('[/\\]$', '')
  reaper.SetExtState('rs5k_automap', 'last_folder', folder, true)

  -- Scan folder
  local all_files = scan_folder(folder)
  if #all_files == 0 then
    reaper.MB('No audio files found in:\n' .. folder, 'Drumsamples → RS5k', 0)
    return
  end

  -- Group files by detected category
  local groups    = {}
  local unmatched = {}

  for _, path in ipairs(all_files) do
    local basename = path:match('[^/\\]+$') or path
    local stem     = basename:gsub('%.[^%.]+$', '')
    local entry    = detect_category(stem)
    if entry then
      local eidx
      for i, e in ipairs(DRUM_MAPPING) do if e == entry then eidx = i; break end end
      if not groups[eidx] then groups[eidx] = { entry = entry, files = {} } end
      groups[eidx].files[#groups[eidx].files + 1] = path
    else
      unmatched[#unmatched + 1] = path
    end
  end

  reaper.Undo_BeginBlock()
  clear_rs5k_instances(track)

  local total_rs5k, total_files = 0, 0

  for _, group in pairs(groups) do
    local entry  = group.entry
    local files  = group.files
    sort_samples(files)

    local chunks = distribute(files, #entry.notes)
    for i, chunk in ipairs(chunks) do
      chunk.note = entry.notes[i]
    end

    for _, chunk in ipairs(chunks) do
      local note = chunk.note
      local name = entry.keywords[1]
      if #chunks > 1 then name = name .. '_' .. note end

      add_rs5k_drum(track, note, chunk.files, name)
      total_rs5k  = total_rs5k  + 1
      total_files = total_files + #chunk.files
    end
  end

  -- Unmatched files → garbage notes above GM drum range (82-127)
  local GARBAGE_START = 82
  local garbage_note = GARBAGE_START
  for _, path in ipairs(unmatched) do
    if garbage_note > 127 then break end
    local basename = path:match('[^/\\]+$') or path
    local name = basename:gsub('%.[^%.]+$', '')
    add_rs5k_drum(track, garbage_note, {path}, name)
    total_rs5k  = total_rs5k  + 1
    total_files = total_files + 1
    garbage_note = garbage_note + 1
  end

  reaper.Undo_EndBlock('Drumsamples → RS5k', -1)
  reaper.UpdateArrange()

  local msg = string.format('%d RS5k instance(s), %d sample(s) loaded.', total_rs5k, total_files)
  if #unmatched > 0 then
    local mapped = math.min(#unmatched, 127 - GARBAGE_START + 1)
    msg = msg .. string.format('\n%d unrecognized file(s) mapped to notes %d-%d.',
      mapped, GARBAGE_START, GARBAGE_START + mapped - 1)
    if #unmatched > mapped then
      msg = msg .. string.format('\n%d file(s) could not be mapped (note range full).', #unmatched - mapped)
    end
  end
  reaper.MB(msg, 'Drumsamples → RS5k', 0)
end

main()
