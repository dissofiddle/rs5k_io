-- @description Create SFZ from samples (auto-detect note/velocity/round-robin)
-- @author dissofiddle
-- @version 0.6
-- @about
--   Detects note, velocity, and round-robin in filenames (no separator
--   required for the note), computes zones, and writes a SFZ file directly.
--   No track needed, no RS5k instances created.
--
--   After choosing the output path, asks whether to save copies of the
--   referenced sample files into a subfolder next to the SFZ (named after
--   the SFZ's own basename, e.g. besh.sfz -> besh/) — makes the export
--   self-contained and portable. Declining keeps the original behavior
--   (paths written relative to the SFZ, using ../ when needed; absolute only across different drives).
--
--   Velocity tokens: v<n>, vel<n>, or l<n> (e.g. vel1, v80, l2).
--   Round-robin tokens: rr<n> (e.g. rr1).
--   A bare number with no such prefix is only ever read as a note (fallback
--   when no letter-note like C4/D#3 is found) — never as velocity/RR.
--
--   If every file shares the exact same note (or no note at all), that's
--   treated as a single instrument with only velocity/round-robin variation,
--   mapped across the whole keyboard [0-127] rather than failing. If no note
--   information exists at all, a dialog asks for a root note (default C3).
--
--   Samples sharing the same note and velocity zone that differ only by
--   their rr token get seq_position/seq_length opcodes (round-robin).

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
-- Velocity / round-robin keyword prefixes (no separator required, but the
-- full contiguous letter run before the digits must match exactly — see
-- classify_prefix below).
-- ---------------------------------------------------------------------------
local VEL_PREFIXES = { v=true, vel=true, l=true }
local RR_PREFIXES  = { rr=true }

-- ---------------------------------------------------------------------------
-- Classify the digit run starting at `digit_start` in `base` by the letter
-- run immediately preceding it. If that run contains a lowercase→uppercase
-- transition (camelCase, e.g. "snareVel1"), only the text from the LAST such
-- transition onward is checked ("Vel" → vel). Otherwise the WHOLE run must
-- match a keyword exactly — "vel1" or "snare_vel1" match, but a fully glued
-- lowercase run like "pianovel1" does not (kept as 'bare').
-- ---------------------------------------------------------------------------
local function classify_prefix(base, digit_start)
  local run_start = digit_start
  while run_start > 1 and base:sub(run_start - 1, run_start - 1):match('%a') do
    run_start = run_start - 1
  end
  local boundary = run_start
  for i = run_start + 1, digit_start - 1 do
    local prev, cur = base:sub(i - 1, i - 1), base:sub(i, i)
    if prev:match('%l') and cur:match('%u') then boundary = i end
  end
  local prefix = base:sub(boundary, digit_start - 1):lower()
  if VEL_PREFIXES[prefix] then return 'vel', boundary end
  if RR_PREFIXES[prefix]  then return 'rr',  boundary end
  return 'bare', digit_start
end

-- ---------------------------------------------------------------------------
-- Extract note and number candidates from a filename stem (no separator
-- required for the note; keyword prefix required for vel/rr).
-- ---------------------------------------------------------------------------
local function extract_candidates(base)
  -- Pass 1: classify every digit run by keyword prefix, independent of notes.
  local digit_runs = {}
  do
    local search_pos = 1
    while true do
      local s, e, num_str = base:find('(%d+)', search_pos)
      if not s then break end
      local kind, tok_start = classify_prefix(base, s)
      table.insert(digit_runs, {
        str = num_str, val = tonumber(num_str),
        s = tok_start, digit_s = s, e = e, kind = kind,
      })
      search_pos = e + 1
    end
  end

  local function digit_claimed(digit_s, digit_e)
    for _, d in ipairs(digit_runs) do
      if d.kind ~= 'bare' and digit_s >= d.digit_s and digit_e <= d.e then return true end
    end
    return false
  end

  -- Pass 2: note-pattern scan; reject a match whose digits were already
  -- claimed by a vel/rr token.
  local notes = {}
  do
    local search_pos = 1
    while true do
      local s, e, full = base:find('([A-Ga-g][#b]?%-?%d+)', search_pos)
      if not s then break end
      local digit_str = full:match('(%d+)$')
      local digit_e = e
      local digit_s = e - #digit_str + 1
      if not digit_claimed(digit_s, digit_e) then
        local midi = note_to_midi(full)
        if midi and midi >= 0 and midi <= 127 then
          table.insert(notes, { str = full, midi = midi, s = s, e = e })
        end
      end
      search_pos = e + 1
    end
  end

  -- Pass 3: final numbers = bare digit runs not absorbed into a note, plus
  -- every vel/rr digit run (always kept).
  local numbers = {}
  for _, d in ipairs(digit_runs) do
    if d.kind == 'bare' then
      local in_note = false
      for _, n in ipairs(notes) do
        if d.digit_s >= n.s and d.e <= n.e then in_note = true; break end
      end
      if not in_note then
        table.insert(numbers, { str = d.str, val = d.val, s = d.digit_s, e = d.e, kind = 'bare' })
      end
    else
      table.insert(numbers, { str = d.str, val = d.val, s = d.s, e = d.e, kind = d.kind })
    end
  end

  return notes, numbers
end

-- ---------------------------------------------------------------------------
-- Auto-detect note, velocity, and round-robin across a list of file paths.
-- Returns: results, report  or  nil, error_message
--   results = sorted list of { path, note (midi int), vel (int|nil), rr (int|nil) }
-- ---------------------------------------------------------------------------
local function auto_detect(file_paths)
  local entries = {}
  for _, path in ipairs(file_paths) do
    local fname = path:match('[/\\]([^/\\]+)$') or path
    local base  = fname:gsub('%.[^%.]+$', '')
    local notes, numbers = extract_candidates(base)
    table.insert(entries, { path=path, fname=fname, base=base, notes=notes, numbers=numbers })
  end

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

  -- Fallback: a bare number (no vel/rr prefix) that varies consistently is
  -- read as the note.
  if not note_rank then
    local max_num_occ = 0
    for _, e in ipairs(entries) do
      if #e.numbers > max_num_occ then max_num_occ = #e.numbers end
    end
    for rank = 1, max_num_occ do
      local vals, all_have = {}, true
      for _, e in ipairs(entries) do
        local ne = e.numbers[rank]
        if ne and ne.kind == 'bare' then
          local v = ne.val
          if v >= 0 and v <= 127 then vals[v] = true else all_have = false end
        else all_have = false end
      end
      local n_unique = 0
      for _ in pairs(vals) do n_unique = n_unique + 1 end
      if all_have and n_unique > 1 then
        for _, e in ipairs(entries) do
          local ne = e.numbers[rank]
          if ne and ne.kind == 'bare' then
            e.notes[1] = { str=ne.str, midi=ne.val, s=ne.s, e=ne.e }
          end
        end
        note_rank = 1; break
      end
    end
  end

  -- Single identical note across all files (e.g. every file says "C3"): a
  -- legitimate use case — one instrument with only velocity/round-robin
  -- variation, meant to span the whole keyboard. zones_for already produces
  -- [0,127] for a lone note value, so just accept any rank where every
  -- entry has the exact same note.
  if not note_rank then
    for rank = 1, max_note_occ do
      local midi_values, all_have = {}, true
      for _, e in ipairs(entries) do
        if e.notes[rank] then midi_values[e.notes[rank].midi] = true
        else all_have = false end
      end
      local n_unique = 0
      for _ in pairs(midi_values) do n_unique = n_unique + 1 end
      if all_have and n_unique == 1 then note_rank = rank; break end
    end
  end

  -- Same idea for a bare number that's identical (not just absent) across
  -- all files.
  if not note_rank then
    local max_num_occ = 0
    for _, e in ipairs(entries) do
      if #e.numbers > max_num_occ then max_num_occ = #e.numbers end
    end
    for rank = 1, max_num_occ do
      local vals, all_have = {}, true
      for _, e in ipairs(entries) do
        local ne = e.numbers[rank]
        if ne and ne.kind == 'bare' and ne.val >= 0 and ne.val <= 127 then
          vals[ne.val] = true
        else all_have = false end
      end
      local n_unique = 0
      for _ in pairs(vals) do n_unique = n_unique + 1 end
      if all_have and n_unique == 1 then
        for _, e in ipairs(entries) do
          local ne = e.numbers[rank]
          e.notes[1] = { str = ne.str, midi = ne.val, s = ne.s, e = ne.e }
        end
        note_rank = 1; break
      end
    end
  end

  -- Last resort: no note information anywhere in the filenames. Ask for a
  -- root note instead of failing outright — a single instrument with only
  -- velocity/round-robin tags and no note token is still a legitimate case
  -- (one sample mapped across the whole keyboard).
  if not note_rank then
    local ret, input = reaper.GetUserInputs('Multisamples → SFZ', 1,
      'No note found in filenames — root note for all files (e.g. C3, or MIDI number):', 'C3')
    if not ret then return nil, 'Cancelled.' end
    local midi = note_to_midi(input:match('^%s*(.-)%s*$'))
    if not midi or midi < 0 or midi > 127 then
      return nil, 'Invalid root note: "' .. input .. '"'
    end
    for _, e in ipairs(entries) do
      e.notes[1] = { str = input, midi = midi, s = 1, e = 0 }
    end
    note_rank = 1
  end

  local results, failed = {}, {}
  for _, e in ipairs(entries) do
    local note_entry = e.notes[note_rank]
    if note_entry and note_entry.midi >= 0 and note_entry.midi <= 127 then
      local vel, rr = nil, nil
      for _, ne in ipairs(e.numbers) do
        if ne.kind == 'vel' and not vel then vel = ne.val end
        if ne.kind == 'rr'  and not rr  then rr  = ne.val end
      end
      table.insert(results, { path=e.path, note=note_entry.midi, vel=vel, rr=rr })
    else
      table.insert(failed, e.fname)
    end
  end

  if #results == 0 then return nil, 'No file recognized after detection.' end

  table.sort(results, function(a, b)
    if a.note ~= b.note then return a.note < b.note end
    if (a.vel or 0) ~= (b.vel or 0) then return (a.vel or 0) < (b.vel or 0) end
    return (a.rr or 0) < (b.rr or 0)
  end)

  -- Build confirmation report
  local function annotate(entry)
    local base = entry.base
    local note_e = entry.notes[note_rank]
    local vel_e, rr_e = nil, nil
    for _, ne in ipairs(entry.numbers) do
      if ne.kind == 'vel' and not vel_e then vel_e = ne end
      if ne.kind == 'rr'  and not rr_e  then rr_e  = ne end
    end
    local spans = {}
    if note_e and note_e.e >= note_e.s then table.insert(spans, { s=note_e.s, e=note_e.e, label='NOTE' }) end
    if vel_e  then table.insert(spans, { s=vel_e.s,  e=vel_e.e,  label='VEL'  }) end
    if rr_e   then table.insert(spans, { s=rr_e.s,   e=rr_e.e,   label='RR'   }) end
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
  local any_vel, any_rr = false, false
  for _, r in ipairs(results) do
    if r.vel then any_vel = true end
    if r.rr  then any_rr  = true end
  end

  local unique_note_count = 0
  do
    local seen = {}
    for _, r in ipairs(results) do
      if not seen[r.note] then seen[r.note] = true; unique_note_count = unique_note_count + 1 end
    end
  end

  local report = string.format('Detection on %d file(s):\n\n', #file_paths)
  report = report .. 'Example: ' .. ex.base .. '\n'
  report = report .. '       → ' .. annotate(ex) .. '\n\n'
  report = report .. string.format('  Note: "%s"\n', ex.notes[note_rank] and ex.notes[note_rank].str or '?')
  if unique_note_count == 1 then
    report = report .. '  → Single note: instance(s) mapped across the whole keyboard [0-127]\n'
  end
  report = report .. '  Velocity: ' .. (any_vel and 'detected (v/vel/l tokens)' or 'not detected, full range [0-127]') .. '\n'
  report = report .. '  Round-robin: ' .. (any_rr and 'detected (rr tokens)' or 'not detected') .. '\n'
  if #failed > 0 then
    report = report .. string.format('  Skipped : %d file(s)\n', #failed)
  end
  report = report .. string.format('\nPreview (first %d of %d):\n', math.min(5, #results), #results)
  for i = 1, math.min(5, #results) do
    local s = results[i]
    local fname = s.path:match('[/\\]([^/\\]+)$') or s.path
    report = report .. string.format('  %-35s  note=%-3d  vel=%-4s  rr=%s\n',
      fname, s.note, s.vel and tostring(s.vel) or 'any', s.rr and tostring(s.rr) or '-')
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

-- Ask for the sample folder: the system folder browser when js_ReaScriptAPI
-- is installed, otherwise a text field. Returns ok, folder.
local function ask_folder(title, caption)
  if reaper.APIExists('JS_Dialog_BrowseForFolder') then
    local rv, path = reaper.JS_Dialog_BrowseForFolder(title, default_folder())
    if rv == 1 and path and path ~= '' then return true, path end
    if rv == 0 then return false, '' end -- cancelled
    -- rv == -1: the dialog failed, fall back to the text field
  end
  return reaper.GetUserInputs(title, 1, caption .. ':,extrawidth=500', default_folder())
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
  -- Normalize separators to forward slash, split into path components.
  -- Works for any position of the SFZ relative to the sample (same folder,
  -- subfolder, parent folder, sibling folder) by walking up with '../'.
  -- Falls back to the absolute path only when the two paths share no root
  -- (e.g. different Windows drive letters).
  local norm_s = abs_path:gsub('\\', '/')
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
    return abs_path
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
-- Write <region> entries for one note zone: samples are grouped by velocity
-- value (nil = single group), and within a group, samples sharing the note
-- and velocity zone that carry a round-robin token get seq_position/
-- seq_length (round-robin), mirroring rs5k_to_sfz.lua's export convention.
-- ---------------------------------------------------------------------------
local function write_note_regions(lines, note, nz, samples_at_note, vel_zones, sfz_dir, sample_map)
  local by_vel, vel_order = {}, {}
  for _, s in ipairs(samples_at_note) do
    local key = s.vel or false
    if not by_vel[key] then by_vel[key] = {}; table.insert(vel_order, key) end
    table.insert(by_vel[key], s)
  end
  table.sort(vel_order, function(a, b)
    if a == false then return true end
    if b == false then return false end
    return a < b
  end)

  local count = 0
  for _, vkey in ipairs(vel_order) do
    local group = by_vel[vkey]
    local lovel, hivel = 0, 127
    if vkey ~= false and vel_zones and vel_zones[note] and vel_zones[note][vkey] then
      local vz = vel_zones[note][vkey]
      lovel, hivel = vz.lo, vz.hi
    end
    local any_rr = false
    for _, s in ipairs(group) do if s.rr then any_rr = true; break end end
    if any_rr then
      table.sort(group, function(a, b) return (a.rr or 0) < (b.rr or 0) end)
    end
    local n = #group
    for i, s in ipairs(group) do
      table.insert(lines, '<region>')
      table.insert(lines, 'sample=' .. (sample_map[s.path] or make_relative(s.path, sfz_dir)))
      table.insert(lines, string.format('lokey=%s hikey=%s', midi_to_note(nz.lo), midi_to_note(nz.hi)))
      table.insert(lines, 'pitch_keycenter=' .. midi_to_note(note))
      table.insert(lines, string.format('lovel=%d hivel=%d', lovel, hivel))
      -- RS5k instances made by rs5k_io have no velocity→volume sensitivity
      -- ("gain for minimum velocity" = 0 dB); SFZ's default is 100.
      table.insert(lines, 'amp_veltrack=0')
      if any_rr and n > 1 then
        table.insert(lines, 'seq_position=' .. i)
        table.insert(lines, 'seq_length=' .. n)
      end
      table.insert(lines, '')
      count = count + 1
    end
  end
  return count
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
local function main()
  -- 1. Get files
  local files, me_err = get_media_explorer_files()
  if not files then
    local ret, folder_input = ask_folder('Multisamples → SFZ', 'Sample folder path')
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

  -- 6. Optionally copy referenced samples into a subfolder next to the SFZ
  local sample_paths = {}
  do
    local seen = {}
    for _, s in ipairs(samples) do
      if not seen[s.path] then seen[s.path] = true; table.insert(sample_paths, s.path) end
    end
  end
  local sample_map = maybe_copy_samples(sfz_path, sfz_dir, sample_paths)

  -- 7. Write SFZ
  local lines = { '// Generated by multisamples_to_sfz.lua', '' }
  local count = 0

  local by_note, note_order = {}, {}
  for _, s in ipairs(samples) do
    if not by_note[s.note] then by_note[s.note] = {}; table.insert(note_order, s.note) end
    table.insert(by_note[s.note], s)
  end
  table.sort(note_order)

  for _, note in ipairs(note_order) do
    local nz = note_zones[note]
    if nz then
      count = count + write_note_regions(lines, note, nz, by_note[note], vel_zones, sfz_dir, sample_map)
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
