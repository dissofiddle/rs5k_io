-- @description Create SFZ from drum kit samples
-- @author Baldwin-disso
-- @version 0.1
-- @about
--   Scans a folder for drum samples, detects instrument type from filenames,
--   and writes a SFZ file. Multiple samples of the same type and note become
--   separate <region> entries with evenly divided velocity ranges.
--   No track needed, no RS5k instances created.

for key in pairs(reaper) do _G[key] = reaper[key] end

local IS_WIN = reaper.GetOS():find('Win') ~= nil
local SEP    = IS_WIN and '\\' or '/'

-- ---------------------------------------------------------------------------
-- Drum mapping (same as drumsamples_to_rs5k.lua — edit here to customize)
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
-- Keyword matching
-- ---------------------------------------------------------------------------
local function pat_escape(s)
  return s:gsub('([%^%$%(%)%%%.%[%]%*%+%-%?])', '%%%1')
end

local function matches_keyword(stem, keyword)
  local s = stem:lower()
  local k = pat_escape(keyword:lower())
  if s:match('%f[%w]' .. k .. '%f[^%w]') then return true end
  if s:match('^'      .. k .. '%f[^%w]') then return true end
  if s:match('%f[%w]' .. k .. '$')        then return true end
  if s == k                               then return true end
  -- Separator-normalized: split into words, check contiguous joins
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

local function detect_category(stem)
  for _, entry in ipairs(DRUM_MAPPING) do
    for _, kw in ipairs(entry.keywords) do
      if matches_keyword(stem, kw) then return entry end
    end
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- Sort samples by trailing integer, then alphabetically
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
  local base, extra = math.floor(n / m), n % m
  local result, idx = {}, 1
  for i = 1, m do
    local count = base + (i <= extra and 1 or 0)
    if count > 0 then
      local chunk = {}
      for j = 1, count do chunk[j] = items[idx]; idx = idx + 1 end
      result[#result + 1] = { note=nil, files=chunk }
    end
  end
  return result
end

-- ---------------------------------------------------------------------------
-- Divide [0, 127] into N equal velocity zones
-- ---------------------------------------------------------------------------
local function vel_zones_equal(n)
  local zones = {}
  for i = 0, n - 1 do
    local lo = math.floor(i * 128 / n)
    local hi = (i == n - 1) and 127 or (math.floor((i + 1) * 128 / n) - 1)
    zones[i + 1] = { lo=lo, hi=hi }
  end
  return zones
end

-- ---------------------------------------------------------------------------
-- Make a sample path relative to the SFZ directory when possible
-- ---------------------------------------------------------------------------
local function make_relative(abs_path, sfz_dir)
  local norm_s = abs_path:gsub('\\', '/')
  local norm_d = sfz_dir:gsub('\\', '/'):gsub('/+$', '') .. '/'
  if norm_s:sub(1, #norm_d) == norm_d then
    return norm_s:sub(#norm_d + 1)
  end
  return abs_path
end

-- ---------------------------------------------------------------------------
-- Scan folder for audio files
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
-- Read a key from reaper.ini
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
  f:close(); return ''
end

local function default_folder()
  local saved = reaper.GetExtState('rs5k_automap', 'last_folder')
  if saved ~= '' then return saved end
  return read_reaper_ini('reaper_sexplorer', 'lastdir')
end

-- ---------------------------------------------------------------------------
-- Get current folder from Media Explorer address bar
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
-- Main
-- ---------------------------------------------------------------------------
local function main()
  -- 1. Determine source folder
  local folder = get_media_explorer_folder()

  if not folder then
    local ret, folder_input = reaper.GetUserInputs(
      'Drumsamples → SFZ', 1, 'Drum kit folder path:,extrawidth=500', default_folder())
    if not ret or folder_input == '' then return end
    folder = folder_input:match('^%s*(.-)%s*$')
  end

  folder = folder:gsub('[/\\]$', '')
  reaper.SetExtState('rs5k_automap', 'last_folder', folder, true)

  -- 2. Scan folder
  local all_files = scan_folder(folder)
  if #all_files == 0 then
    reaper.MB('No audio files found in:\n' .. folder, 'Drumsamples → SFZ', 0)
    return
  end

  -- 3. Group by category
  local groups = {}
  local unmatched = {}

  for _, path in ipairs(all_files) do
    local basename = path:match('[^/\\]+$') or path
    local stem     = basename:gsub('%.[^%.]+$', '')
    local entry    = detect_category(stem)
    if entry then
      local eidx
      for i, e in ipairs(DRUM_MAPPING) do if e == entry then eidx = i; break end end
      if not groups[eidx] then groups[eidx] = { entry=entry, files={} } end
      groups[eidx].files[#groups[eidx].files + 1] = path
    else
      unmatched[#unmatched + 1] = path
    end
  end

  -- 4. Output path
  local sfz_path
  if reaper.APIExists('JS_Dialog_BrowseForSaveFile') then
    local ok, path = reaper.JS_Dialog_BrowseForSaveFile(
      'Save SFZ', folder, 'drumkit.sfz',
      'SFZ files (.sfz)\0*.sfz\0All files\0*.*\0')
    if not ok or path == '' then return end
    sfz_path = path
  else
    local ok, path = reaper.GetUserInputs(
      'Drumsamples → SFZ', 1, 'Output path (.sfz):,extrawidth=500', folder .. SEP .. 'drumkit.sfz')
    if not ok or path == '' then return end
    sfz_path = path:match('^%s*(.-)%s*$')
  end
  if not sfz_path:lower():match('%.sfz$') then sfz_path = sfz_path .. '.sfz' end

  local sfz_dir = sfz_path:match('^(.*[/\\])') or './'
  sfz_dir = sfz_dir:gsub('[/\\]$', '')

  -- 6. Build and write SFZ
  local lines = { '// Generated by drumsamples_to_sfz.lua', '' }
  local total_regions = 0

  -- Iterate DRUM_MAPPING order for consistent output
  for eidx = 1, #DRUM_MAPPING do
    local group = groups[eidx]
    if group then
      local entry = group.entry
      local files = group.files
      sort_samples(files)

      local chunks = distribute(files, #entry.notes)
      for i, chunk in ipairs(chunks) do chunk.note = entry.notes[i] end

      for _, chunk in ipairs(chunks) do
        local note = chunk.note
        local vel_z = vel_zones_equal(#chunk.files)

        for i, path in ipairs(chunk.files) do
          table.insert(lines, '<region>')
          table.insert(lines, 'sample=' .. make_relative(path, sfz_dir))
          table.insert(lines, string.format('lokey=%d hikey=%d', note, note))
          table.insert(lines, 'pitch_keycenter=' .. note)
          table.insert(lines, string.format('lovel=%d hivel=%d', vel_z[i].lo, vel_z[i].hi))
          table.insert(lines, '')
          total_regions = total_regions + 1
        end
      end
    end
  end

  -- Unmatched files → garbage notes above GM drum range (82-127)
  local GARBAGE_START = 82
  local garbage_note = GARBAGE_START
  for _, path in ipairs(unmatched) do
    if garbage_note > 127 then break end
    table.insert(lines, '<region>')
    table.insert(lines, 'sample=' .. make_relative(path, sfz_dir))
    table.insert(lines, string.format('lokey=%d hikey=%d', garbage_note, garbage_note))
    table.insert(lines, 'pitch_keycenter=' .. garbage_note)
    table.insert(lines, 'lovel=0 hivel=127')
    table.insert(lines, '')
    total_regions = total_regions + 1
    garbage_note = garbage_note + 1
  end

  local f = io.open(sfz_path, 'w')
  if not f then
    reaper.MB('Cannot write:\n' .. sfz_path, 'Drumsamples → SFZ', 0)
    return
  end
  f:write(table.concat(lines, '\n'))
  f:close()

  local msg = string.format('%d region(s) written.\n%s', total_regions, sfz_path)
  if #unmatched > 0 then
    local mapped = math.min(#unmatched, 127 - GARBAGE_START + 1)
    msg = msg .. string.format('\n%d unrecognized file(s) mapped to notes %d-%d.',
      mapped, GARBAGE_START, GARBAGE_START + mapped - 1)
  end
  reaper.MB(msg, 'Drumsamples → SFZ', 0)
end

main()
