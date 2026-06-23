-- @description Create SFZ from samples (auto-detect note/velocity)
-- @author Baldwin-disso
-- @version 0.1
-- @about
--   Detects note and velocity in filenames (no assumed separator),
--   computes midpoint zones, and writes a SFZ file directly.
--   No track needed, no RS5k instances created.

for key in pairs(reaper) do _G[key] = reaper[key] end

local IS_WIN = reaper.GetOS():find('Win') ~= nil
local SEP    = IS_WIN and '\\' or '/'

-- ---------------------------------------------------------------------------
-- Note string → MIDI  (e.g. "C4"→60, "D#3"→51, "Bb-1"→10, "60"→60)
-- ---------------------------------------------------------------------------
local NOTE_MAP = { C=0,D=2,E=4,F=5,G=7,A=9,B=11, c=0,d=2,e=4,f=5,g=7,a=9,b=11 }

local function note_to_midi(s)
  s = s:match('^%s*(.-)%s*$')
  local n = tonumber(s)
  if n then return math.floor(n + 0.5) end
  local letter, acc, oct = s:match('^([A-Ga-g])([#b]?)(%-?%d+)$')
  if not letter then return nil end
  local semi = NOTE_MAP[letter]
  if acc == '#' then semi = semi + 1 elseif acc == 'b' then semi = semi - 1 end
  return (tonumber(oct) + 1) * 12 + semi
end

-- MIDI → note name (e.g. 60 → "C4")
local NOTE_NAMES = {'C','C#','D','D#','E','F','F#','G','G#','A','A#','B'}
local function midi_to_note(n)
  n = math.floor(n + 0.5)
  return NOTE_NAMES[(n % 12) + 1] .. (math.floor(n / 12) - 1)
end

-- ---------------------------------------------------------------------------
-- Extract note and number candidates from a filename stem
-- ---------------------------------------------------------------------------
local function extract_candidates(base)
  local notes = {}
  local search_pos = 1
  while search_pos <= #base do
    local s, e, full = base:find('([A-Ga-g][#b]?%-?%d+)', search_pos)
    if not s then break end
    local midi = note_to_midi(full)
    if midi and midi >= 0 and midi <= 127 then
      table.insert(notes, { str=full, midi=midi, s=s, e=e })
    end
    search_pos = e + 1
  end

  local numbers = {}
  local search_pos2 = 1
  while search_pos2 <= #base do
    local s, e, num_str = base:find('(%d+)', search_pos2)
    if not s then break end
    local in_note = false
    for _, n in ipairs(notes) do
      if s >= n.s and e <= n.e then in_note = true; break end
    end
    if not in_note then
      local val = tonumber(num_str)
      if val then table.insert(numbers, { str=num_str, val=val, s=s, e=e }) end
    end
    search_pos2 = e + 1
  end

  return notes, numbers
end

-- ---------------------------------------------------------------------------
-- Auto-detect note and velocity position across a list of file paths
-- Returns: results, report  or  nil, error_message
--   results = sorted list of { path, note (midi int), vel (int|nil) }
-- ---------------------------------------------------------------------------
local function auto_detect(file_paths)
  local entries = {}
  for _, path in ipairs(file_paths) do
    local fname = path:match('[/\\]([^/\\]+)$') or path
    local base  = fname:gsub('%.[^%.]+$', '')
    local notes, numbers = extract_candidates(base)
    table.insert(entries, { path=path, fname=fname, base=base, notes=notes, numbers=numbers })
  end

  -- Find the note occurrence rank that varies across files
  local max_note_occ = 0
  for _, e in ipairs(entries) do
    if #e.notes > max_note_occ then max_note_occ = #e.notes end
  end

  local note_rank = nil
  for rank = 1, max_note_occ do
    local midi_values, all_have = {}, true
    for _, e in ipairs(entries) do
      if e.notes[rank] then midi_values[e.notes[rank].midi] = true
      else all_have = false end
    end
    local n_unique = 0
    for _ in pairs(midi_values) do n_unique = n_unique + 1 end
    if all_have and n_unique > 1 then note_rank = rank; break end
  end

  if not note_rank then
    local best_unique = 1
    for rank = 1, max_note_occ do
      local midi_values = {}
      for _, e in ipairs(entries) do
        if e.notes[rank] then midi_values[e.notes[rank].midi] = true end
      end
      local n_unique = 0
      for _ in pairs(midi_values) do n_unique = n_unique + 1 end
      if n_unique > best_unique then best_unique = n_unique; note_rank = rank end
    end
  end

  if not note_rank then
    local max_num_occ = 0
    for _, e in ipairs(entries) do
      if #e.numbers > max_num_occ then max_num_occ = #e.numbers end
    end
    for rank = 1, max_num_occ do
      local vals, all_have = {}, true
      for _, e in ipairs(entries) do
        if e.numbers[rank] then
          local v = e.numbers[rank].val
          if v >= 0 and v <= 127 then vals[v] = true else all_have = false end
        else all_have = false end
      end
      local n_unique = 0
      for _ in pairs(vals) do n_unique = n_unique + 1 end
      if all_have and n_unique > 1 then
        for _, e in ipairs(entries) do
          if e.numbers[rank] then
            e.notes[1] = { str=e.numbers[rank].str, midi=e.numbers[rank].val,
                           s=e.numbers[rank].s, e=e.numbers[rank].e }
          end
        end
        note_rank = 1; break
      end
    end
  end

  if not note_rank then
    local sample = entries[1]
    local msg = 'Cannot detect note position.\n\n'
    if sample then
      msg = msg .. 'Example name: "' .. sample.base .. '"\n'
      if #sample.notes == 0 then
        msg = msg .. '→ No note pattern found (e.g. C4, D#3, Bb2).\n'
      else
        msg = msg .. '→ Notes found but identical across all files.\n'
      end
    end
    return nil, msg
  end

  local max_num_occ = 0
  for _, e in ipairs(entries) do
    if #e.numbers > max_num_occ then max_num_occ = #e.numbers end
  end

  local vel_rank = nil
  for rank = 1, max_num_occ do
    local vals, count = {}, 0
    for _, e in ipairs(entries) do
      if e.numbers[rank] then
        local v = e.numbers[rank].val
        if v >= 1 and v <= 127 then vals[v] = true; count = count + 1 end
      end
    end
    local n_unique = 0
    for _ in pairs(vals) do n_unique = n_unique + 1 end
    if n_unique > 1 and count >= math.ceil(#entries * 0.8) then
      vel_rank = rank; break
    end
  end

  local results, failed = {}, {}
  for _, e in ipairs(entries) do
    local note_entry = e.notes[note_rank]
    if note_entry and note_entry.midi >= 0 and note_entry.midi <= 127 then
      local vel = nil
      if vel_rank and e.numbers[vel_rank] then
        local v = e.numbers[vel_rank].val
        if v >= 1 and v <= 127 then vel = v end
      end
      table.insert(results, { path=e.path, note=note_entry.midi, vel=vel })
    else
      table.insert(failed, e.fname)
    end
  end

  if #results == 0 then return nil, 'No file recognized after detection.' end

  table.sort(results, function(a, b)
    if a.note ~= b.note then return a.note < b.note end
    return (a.vel or 0) < (b.vel or 0)
  end)

  -- Build confirmation report
  local function annotate(entry)
    local base = entry.base
    local note_e = entry.notes[note_rank]
    local num_e  = vel_rank and entry.numbers[vel_rank]
    local spans = {}
    if note_e then table.insert(spans, { s=note_e.s, e=note_e.e, label='NOTE' }) end
    if num_e  then table.insert(spans, { s=num_e.s,  e=num_e.e,  label='VEL'  }) end
    table.sort(spans, function(a, b) return a.s > b.s end)
    local annotated = base
    for _, sp in ipairs(spans) do
      annotated = annotated:sub(1, sp.s-1)
                  .. '[' .. sp.label .. ':' .. annotated:sub(sp.s, sp.e) .. ']'
                  .. annotated:sub(sp.e+1)
    end
    return annotated
  end

  local ex = entries[1]
  local report = string.format('Detection on %d file(s):\n\n', #file_paths)
  report = report .. 'Example: ' .. ex.base .. '\n'
  report = report .. '       → ' .. annotate(ex) .. '\n\n'
  report = report .. string.format('  Note     (occ. #%d): "%s"\n',
    note_rank, ex.notes[note_rank] and ex.notes[note_rank].str or '?')
  if vel_rank and ex.numbers[vel_rank] then
    report = report .. string.format('  Velocity (occ. #%d): "%s"\n', vel_rank, ex.numbers[vel_rank].str)
  else
    report = report .. '  Velocity: not detected, full range [0-127]\n'
  end
  if #failed > 0 then
    report = report .. string.format('  Skipped : %d file(s)\n', #failed)
  end
  report = report .. string.format('\nPreview (first %d of %d):\n', math.min(5, #results), #results)
  for i = 1, math.min(5, #results) do
    local s = results[i]
    local fname = s.path:match('[/\\]([^/\\]+)$') or s.path
    report = report .. string.format('  %-35s  note=%-3d  vel=%s\n',
      fname, s.note, s.vel and tostring(s.vel) or 'any')
  end

  return results, report
end

-- ---------------------------------------------------------------------------
-- Zone helpers
-- ---------------------------------------------------------------------------
local function zones_for(sorted_vals, lo_floor, hi_ceil)
  local z = {}
  local n = #sorted_vals
  for i, v in ipairs(sorted_vals) do
    local lo = (i==1) and lo_floor or  math.ceil((sorted_vals[i-1]+v)/2)
    local hi = (i==n) and hi_ceil  or (math.ceil((v+sorted_vals[i+1])/2) - 1)
    z[v] = { lo=lo, hi=hi }
  end
  return z
end

-- Uniform split matching RS5k FILE list distribution (layer / balanced mode)
local function zones_uniform(sorted_vels)
  local n = #sorted_vels
  local z = {}
  for i, v in ipairs(sorted_vels) do
    local lo = math.floor((i - 1) * 128 / n)
    local hi = (i == n) and 127 or (math.floor(i * 128 / n) - 1)
    z[v] = { lo=lo, hi=hi }
  end
  return z
end

-- Value-as-upper-bound (unbalanced): vel32 → [0-32], vel64 → [33-64]
local function vel_zones_from_values(sorted_vels)
  local z = {}
  for i, v in ipairs(sorted_vels) do
    z[v] = { lo = (i == 1) and 0 or (sorted_vels[i-1] + 1), hi = v }
  end
  return z
end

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

local function build_zones(samples)
  local note_set = {}
  for _, s in ipairs(samples) do note_set[s.note] = true end
  local notes = {}
  for n in pairs(note_set) do table.insert(notes, n) end
  table.sort(notes)
  local note_zones = zones_for(notes, 0, 127)

  local vel_sets, has_vel = {}, false
  for _, s in ipairs(samples) do
    if s.vel then
      has_vel = true
      vel_sets[s.note] = vel_sets[s.note] or {}
      vel_sets[s.note][s.vel] = true
    end
  end
  local vel_zones = nil
  if has_vel then
    -- detect mode from first note's vel set (assumed consistent across notes)
    local ref_vels = nil
    for _, vset in pairs(vel_sets) do
      local vels = {}
      for v in pairs(vset) do table.insert(vels, v) end
      table.sort(vels)
      ref_vels = vels; break
    end
    local use_uniform = ref_vels and (is_layer_mode(ref_vels) or is_balanced(ref_vels))
    vel_zones = {}
    for note, vset in pairs(vel_sets) do
      local vels = {}
      for v in pairs(vset) do table.insert(vels, v) end
      table.sort(vels)
      vel_zones[note] = use_uniform and zones_uniform(vels) or vel_zones_from_values(vels)
    end
  end
  return note_zones, vel_zones
end

-- ---------------------------------------------------------------------------
-- Media Explorer: get selected files
-- ---------------------------------------------------------------------------
local function get_media_explorer_files()
  if not reaper.APIExists('JS_Window_Find') then
    return nil, 'js_ReaScriptAPI not installed'
  end
  local hwnd
  local titles = { reaper.JS_Localize('Media Explorer', 'common'), 'Media Explorer' }
  for _, t in ipairs(titles) do
    if t and t ~= '' then
      hwnd = reaper.JS_Window_Find(t, true) or reaper.JS_Window_Find(t, false)
      if hwnd then break end
    end
  end
  if not hwnd then return nil, 'Media Explorer not found (is it open?)' end

  local function win_text(h)
    local _, t = reaper.JS_Window_GetTitle(h, '', 4096)
    return t or ''
  end
  local function is_path(s)
    return s ~= '' and (s:match('^/') or s:match('^%a:[/\\]') or s:match('^\\\\') or s:match('^~/'))
  end

  local folder = ''
  if reaper.APIExists('JS_Window_EnumChild') then
    local _, csv = reaper.JS_Window_EnumChild(hwnd)
    if csv and csv ~= '' then
      for token in csv:gmatch('[^,]+') do
        local h = tonumber(token)
        if h and h ~= 0 then
          local text = win_text(h)
          if is_path(text) then folder = text:gsub('[/\\]$', ''); break end
        end
      end
    end
  end
  if folder == '' then
    for _, id in ipairs({ 1002, 1001, 1003, 1004, 1005, 1010, 100, 101, 200 }) do
      local child = reaper.JS_Window_FindChildByID(hwnd, id)
      if child then
        local text = win_text(child)
        if is_path(text) then folder = text:gsub('[/\\]$', ''); break end
        local sub = reaper.JS_Window_FindChildByID(child, 1001)
        if sub then
          text = win_text(sub)
          if is_path(text) then folder = text:gsub('[/\\]$', ''); break end
        end
      end
    end
  end

  local lv = nil
  if reaper.APIExists('JS_Window_EnumChild') and reaper.APIExists('JS_Window_GetClassName') then
    local _, csv = reaper.JS_Window_EnumChild(hwnd)
    if csv and csv ~= '' then
      for token in csv:gmatch('[^,]+') do
        local h = tonumber(token)
        if h and h ~= 0 then
          local _, cls = reaper.JS_Window_GetClassName(h, '', 64)
          if cls and (cls:lower():find('listview') or cls:lower():find('reaper_list')) then
            lv = h; break
          end
        end
      end
    end
  end
  if not lv then
    local container = reaper.JS_Window_FindChildByID(hwnd, 0)
    lv = (container and reaper.JS_Window_FindChildByID(container, 1000))
      or reaper.JS_Window_FindChildByID(hwnd, 1000)
  end
  if not lv then
    return nil, 'ListView not found (run debug_media_explorer.lua to diagnose)'
  end

  local sel_count, sel_indexes = reaper.JS_ListView_ListAllSelItems(lv)
  if sel_count == 0 then return nil, 'No file selected in Media Explorer' end

  local files = {}
  for idx_str in sel_indexes:gmatch('[^,]+') do
    local name = reaper.JS_ListView_GetItemText(lv, tonumber(idx_str), 0)
    if name and name ~= '' then
      local p1 = folder ~= '' and (folder .. '/' .. name) or name
      local p2 = folder ~= '' and (folder .. '\\' .. name) or name
      if     reaper.file_exists(p1) then table.insert(files, p1)
      elseif reaper.file_exists(p2) then table.insert(files, p2)
      end
    end
  end
  if #files == 0 then
    return nil, folder == '' and 'Unknown folder — cannot resolve selected files'
                             or 'Cannot resolve selected files in: ' .. folder
  end
  return files
end

-- ---------------------------------------------------------------------------
-- Folder scan + fallback helpers
-- ---------------------------------------------------------------------------
local AUDIO_EXT = { wav=1,wave=1,aif=1,aiff=1,flac=1,ogg=1,mp3=1 }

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

local function scan_folder(folder)
  local files, i = {}, 0
  while true do
    local name = reaper.EnumerateFiles(folder, i)
    if not name then break end
    local ext = name:match('%.([^%.]+)$')
    if ext and AUDIO_EXT[ext:lower()] then
      table.insert(files, folder .. SEP .. name)
    end
    i = i + 1
  end
  return files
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
-- Main
-- ---------------------------------------------------------------------------
local function main()
  -- 1. Get files
  local files, me_err = get_media_explorer_files()
  if not files then
    local ret, folder_input = reaper.GetUserInputs(
      'Multisamples → SFZ', 1, 'Sample folder path:,extrawidth=500', default_folder())
    if not ret or folder_input == '' then return end
    folder_input = folder_input:match('^%s*(.-)%s*$'):gsub('[/\\]$', '')
    reaper.SetExtState('rs5k_automap', 'last_folder', folder_input, true)
    files = scan_folder(folder_input)
    if #files == 0 then
      reaper.MB('No audio files found in:\n' .. folder_input, 'Multisamples → SFZ', 0)
      return
    end
  end

  -- 2. Auto-detect
  local samples, report = auto_detect(files)
  if not samples then
    reaper.MB('Detection failed:\n\n' .. report, 'Multisamples → SFZ', 0)
    return
  end

  -- 3. Confirm
  local confirmed = reaper.MB(report .. '\nProceed?', 'Multisamples → SFZ', 4)
  if confirmed ~= 6 then return end

  -- 4. Output path
  local sfz_path
  if reaper.APIExists('JS_Dialog_BrowseForSaveFile') then
    local ok, path = reaper.JS_Dialog_BrowseForSaveFile(
      'Save SFZ', '', 'samples.sfz',
      'SFZ files (.sfz)\0*.sfz\0All files\0*.*\0')
    if not ok or path == '' then return end
    sfz_path = path
  else
    local ok, path = reaper.GetUserInputs(
      'Multisamples → SFZ', 1, 'Output path (.sfz):,extrawidth=500', '')
    if not ok or path == '' then return end
    sfz_path = path:match('^%s*(.-)%s*$')
  end
  if not sfz_path:lower():match('%.sfz$') then sfz_path = sfz_path .. '.sfz' end

  local sfz_dir = sfz_path:match('^(.*[/\\])') or './'
  sfz_dir = sfz_dir:gsub('[/\\]$', '')

  -- 5. Build zones
  local note_zones, vel_zones = build_zones(samples)

  -- 6. Write SFZ
  local lines = { '// Generated by multisamples_to_sfz.lua', '' }
  local count = 0

  for _, s in ipairs(samples) do
    local nz = note_zones[s.note]
    if nz then
      local lovel, hivel = 0, 127
      if vel_zones and vel_zones[s.note] and s.vel then
        local vz = vel_zones[s.note][s.vel]
        if vz then lovel, hivel = vz.lo, vz.hi end
      end
      table.insert(lines, '<region>')
      table.insert(lines, 'sample=' .. make_relative(s.path, sfz_dir))
      table.insert(lines, string.format('lokey=%s hikey=%s',
        midi_to_note(nz.lo), midi_to_note(nz.hi)))
      table.insert(lines, 'pitch_keycenter=' .. midi_to_note(s.note))
      table.insert(lines, string.format('lovel=%d hivel=%d', lovel, hivel))
      table.insert(lines, '')
      count = count + 1
    end
  end

  local f = io.open(sfz_path, 'w')
  if not f then
    reaper.MB('Cannot write:\n' .. sfz_path, 'Multisamples → SFZ', 0)
    return
  end
  f:write(table.concat(lines, '\n'))
  f:close()

  reaper.MB(string.format('%d region(s) written.\n%s', count, sfz_path), 'Multisamples → SFZ', 0)
end

main()
