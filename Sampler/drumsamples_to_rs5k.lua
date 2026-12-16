-- @description Map a drum kit folder to ReaSamplOmatic5000 instances
-- @author dissofiddle
-- @version 0.6
-- @about
--   Scans a folder for drum samples, detects instrument type from filenames,
--   and creates one RS5k instance per MIDI note.
--
--   Velocity tokens: v<n>, vel<n>, or l<n> (e.g. vel1, v80, l2).
--   Round-robin tokens: rr<n> (e.g. rr1).
--   Pad tokens: pad<n> (e.g. pad1) — bypasses keyword category detection
--   entirely and assigns the fixed note 36 + (n-1): pad1=36, pad2=37, etc.
--   Pad tags have priority: a keyword-detected instrument whose note is
--   taken by a padN moves to the category's next free note, or to the
--   overflow range (82+) if none is left.
--
--   Within a category (or a shared padN), files are grouped into
--   "instruments": two files belong to the same instrument if the only
--   difference between their names (once the category keyword is ignored)
--   is velocity/round-robin tokens. Different instruments are distributed
--   one per target note; if there are more instruments than notes for a
--   category, the extras spill onto notes above the GM drum range (82+),
--   same as unrecognized files — velocity/round-robin layering is preserved
--   on overflow.
--
--   Files sharing the same padN must otherwise share the same name (only
--   vel/rr tokens may differ) — a mismatch is a naming error and aborts the
--   script before anything is created or modified on the track.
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
--   notes    : target MIDI notes for distinct instruments in this category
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
-- Velocity / round-robin / pad keyword prefixes (no separator required, but
-- the full contiguous letter run before the digits must match exactly, or
-- from the last camelCase boundary onward — see classify_prefix).
-- ---------------------------------------------------------------------------
local VEL_PREFIXES = { v=true, vel=true, l=true }
local RR_PREFIXES  = { rr=true }
local PAD_PREFIXES = { pad=true }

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
  if PAD_PREFIXES[prefix] then return 'pad', boundary end
  return 'bare', digit_start
end

-- ---------------------------------------------------------------------------
-- Extract vel/rr/pad tokens from a filename stem. Unlike the melodic script,
-- drum filenames don't encode a note-by-letter (note comes from the category
-- keyword or the pad token), so there's no note/digit collision to resolve —
-- just classify every digit run directly.
-- ---------------------------------------------------------------------------
local function extract_tokens(stem)
  local tokens = {}
  local search_pos = 1
  while true do
    local s, e, num_str = stem:find('(%d+)', search_pos)
    if not s then break end
    local kind, tok_start = classify_prefix(stem, s)
    table.insert(tokens, { str = num_str, val = tonumber(num_str), s = tok_start, e = e, kind = kind })
    search_pos = e + 1
  end
  return tokens
end

-- ---------------------------------------------------------------------------
-- Remove a list of [s,e] spans (1-based, inclusive) from `stem`, then
-- collapse doubled/leading/trailing separators.
-- ---------------------------------------------------------------------------
local function strip_spans(stem, spans)
  local sorted = {}
  for _, sp in ipairs(spans) do sorted[#sorted + 1] = sp end
  table.sort(sorted, function(a, b) return a.s > b.s end)
  local out = stem
  for _, sp in ipairs(sorted) do
    out = out:sub(1, sp.s - 1) .. out:sub(sp.e + 1)
  end
  out = out:gsub('[_%-]+', '_'):gsub('^[_%-]+', ''):gsub('[_%-]+$', '')
  return out
end

-- ---------------------------------------------------------------------------
-- Parse one filename stem: vel/rr/pad values, and the "base identity" used
-- to group files into the same instrument (stem with vel/rr tokens removed;
-- the pad token, if any, is kept, since it must match exactly across files
-- sharing the same padN — that's the naming-conflict check).
-- ---------------------------------------------------------------------------
local function parse_stem(stem)
  local tokens = extract_tokens(stem)
  local vel, rr, pad = nil, nil, nil
  local strip = {}
  for _, t in ipairs(tokens) do
    if t.kind == 'vel' and not vel then vel = t.val end
    if t.kind == 'rr'  and not rr  then rr  = t.val end
    if t.kind == 'pad' and not pad then pad = t.val end
    if t.kind == 'vel' or t.kind == 'rr' then
      table.insert(strip, { s = t.s, e = t.e })
    end
  end
  local base_id = strip_spans(stem, strip)
  return { vel = vel, rr = rr, pad = pad, base_id = base_id, base_key = base_id:lower() }
end

-- ---------------------------------------------------------------------------
-- Velocity mode detection (same convention as multisamples_to_rs5k.lua)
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
    local expected = math.floor(i * 127 / n + 0.5)
    if math.abs(v - expected) > tolerance then return false end
  end
  return true
end

local function vel_zones_from_values(sorted_vels)
  local z = {}
  for i, v in ipairs(sorted_vels) do
    z[v] = { lo = (i == 1) and 0 or (sorted_vels[i-1] + 1), hi = v }
  end
  return z
end

-- Equal-width bands over [0,127] for N distinct values, in ascending order.
local function even_split_zones(sorted_vals)
  local z = {}
  local n = #sorted_vals
  local range = 128
  for i, v in ipairs(sorted_vals) do
    local lo = math.floor((i - 1) * range / n)
    local hi = (i == n) and 127 or (math.floor(i * range / n) - 1)
    z[v] = { lo = lo, hi = hi }
  end
  return z
end

-- ---------------------------------------------------------------------------
-- Create one RS5k instance for a single drum sample at a fixed note.
-- ---------------------------------------------------------------------------
local function configure_drum_common(track, fx, note, lovel, hivel)
  local note_norm = note / 127
  reaper.TrackFX_SetParamNormalized(track, fx,  2, 0.5)  -- 0 dB, no velocity-gain sensitivity
  reaper.TrackFX_SetParamNormalized(track, fx,  3, note_norm)
  reaper.TrackFX_SetParamNormalized(track, fx,  4, note_norm)
  reaper.TrackFX_SetParamNormalized(track, fx,  5, 0.5)  -- no pitch shift
  reaper.TrackFX_SetParamNormalized(track, fx,  6, 0.5)
  -- param 7 = MIDI channel filter → do not touch
  reaper.TrackFX_SetParamNormalized(track, fx,  9, 0)
  reaper.TrackFX_SetParamNormalized(track, fx, 11, 0) -- one-shot: ignore note-off
  reaper.TrackFX_SetParamNormalized(track, fx, 12, 0) -- loop off (no filename convention for loop points)
  reaper.TrackFX_SetParamNormalized(track, fx, 17, lovel / 127)
  reaper.TrackFX_SetParamNormalized(track, fx, 18, hivel / 127)
end

local function add_rs5k_drum_single(track, note, path, lovel, hivel, name, rr_index, rr_count)
  local fx = reaper.TrackFX_AddByName(track, 'ReaSamplOmatic5000 (Cockos)', false, -1)
  if fx < 0 then return end
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'FILE0', path)
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'DONE',  '')
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'MODE',  2)
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'renamed_name', name)
  configure_drum_common(track, fx, note, lovel, hivel)
  if rr_index and rr_count and rr_count > 1 then
    reaper.TrackFX_SetParamNormalized(track, fx, 19, 1 / (rr_count - rr_index + 1))
    reaper.TrackFX_SetParamNormalized(track, fx, 20, 1)
    reaper.TrackFX_SetParamNormalized(track, fx, 21, 1)
  end
  reaper.TrackFX_SetOpen(track, fx, false)
end

-- FILE list instance: RS5k auto-distributes across velocity (0-127). Used
-- for layer/balanced velocity (or no velocity at all) when there's no
-- round-robin in the group.
local function add_rs5k_drum_filelist(track, note, paths, name)
  local fx = reaper.TrackFX_AddByName(track, 'ReaSamplOmatic5000 (Cockos)', false, -1)
  if fx < 0 then return end
  for i, path in ipairs(paths) do
    reaper.TrackFX_SetNamedConfigParm(track, fx, 'FILE' .. (i - 1), path)
  end
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'DONE', '')
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'MODE', 2)
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'renamed_name', name)
  configure_drum_common(track, fx, note, 0, 127)
  reaper.TrackFX_SetOpen(track, fx, false)
end

-- ---------------------------------------------------------------------------
-- Build the RS5k instance(s) for one instrument group (a set of files
-- sharing the same base identity) at a fixed note. Returns the number of
-- RS5k instances created.
-- ---------------------------------------------------------------------------
local function build_drum_group(track, note, files, parsed, name)
  if #files == 0 then return 0 end

  local vel_list, seen_vel = {}, {}
  local any_rr = false
  for _, path in ipairs(files) do
    local p = parsed[path]
    if p.vel and not seen_vel[p.vel] then seen_vel[p.vel] = true; table.insert(vel_list, p.vel) end
    if p.rr then any_rr = true end
  end
  table.sort(vel_list)

  local vel_mode = 'none'
  if #vel_list > 0 then
    if is_layer_mode(vel_list) then vel_mode = 'layer'
    elseif is_balanced(vel_list) then vel_mode = 'balanced'
    else vel_mode = 'unbalanced' end
  end

  if not any_rr then
    if vel_mode == 'unbalanced' then
      local zones = vel_zones_from_values(vel_list)
      for _, path in ipairs(files) do
        local p = parsed[path]
        local lovel, hivel = 0, 127
        if p.vel and zones[p.vel] then lovel, hivel = zones[p.vel].lo, zones[p.vel].hi end
        add_rs5k_drum_single(track, note, path, lovel, hivel, name)
      end
      return #files
    else
      local sorted = {}
      for _, path in ipairs(files) do table.insert(sorted, path) end
      table.sort(sorted, function(a, b) return (parsed[a].vel or 0) < (parsed[b].vel or 0) end)
      add_rs5k_drum_filelist(track, note, sorted, name)
      return 1
    end
  end

  -- Round-robin present: explicit velocity zones, one instance per file,
  -- chained round-robin within each zone.
  local buckets, vel_order = {}, {}
  for _, path in ipairs(files) do
    local key = parsed[path].vel or false
    if buckets[key] == nil then buckets[key] = {}; table.insert(vel_order, key) end
    table.insert(buckets[key], path)
  end
  table.sort(vel_order, function(a, b)
    if a == false then return true end
    if b == false then return false end
    return a < b
  end)

  local zones = {}
  if #vel_order == 1 and vel_order[1] == false then
    zones[false] = { lo = 0, hi = 127 }
  elseif vel_mode == 'layer' or vel_mode == 'balanced' then
    zones = even_split_zones(vel_order)
  else
    zones = vel_zones_from_values(vel_order)
  end

  local created = 0
  for _, vkey in ipairs(vel_order) do
    local bucket = buckets[vkey]
    local vz = zones[vkey]
    table.sort(bucket, function(a, b) return (parsed[a].rr or 0) < (parsed[b].rr or 0) end)
    if #bucket == 1 then
      add_rs5k_drum_single(track, note, bucket[1], vz.lo, vz.hi, name)
      created = created + 1
    else
      for i, path in ipairs(bucket) do
        add_rs5k_drum_single(track, note, path, vz.lo, vz.hi, name, i, #bucket)
      end
      created = created + #bucket
    end
  end
  return created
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
    local ret, folder_input = ask_folder('Drumsamples → RS5k', 'Drum kit folder path')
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

  -- Parse every file
  local parsed = {}
  for _, path in ipairs(all_files) do
    local basename = path:match('[^/\\]+$') or path
    local stem = basename:gsub('%.[^%.]+$', '')
    parsed[path] = parse_stem(stem)
  end

  -- Step 0: pad naming-conflict validation, BEFORE any track modification.
  -- Files sharing the same padN must have the same base identity — anything
  -- else is a naming mistake, and we abort rather than guess.
  local pad_groups, pad_order = {}, {}
  for _, path in ipairs(all_files) do
    local pad = parsed[path].pad
    if pad then
      if not pad_groups[pad] then pad_groups[pad] = {}; table.insert(pad_order, pad) end
      table.insert(pad_groups[pad], path)
    end
  end
  table.sort(pad_order)
  local pad_taken, displaced = {}, 0
  for _, pad in ipairs(pad_order) do pad_taken[36 + (pad - 1)] = true end

  for _, pad in ipairs(pad_order) do
    local files = pad_groups[pad]
    local ref_key = parsed[files[1]].base_key
    local conflicts = {}
    for _, path in ipairs(files) do
      if parsed[path].base_key ~= ref_key then table.insert(conflicts, path) end
    end
    if #conflicts > 0 then
      local msg = string.format(
        'Naming conflict on "pad%d": files sharing the same pad number must ' ..
        'otherwise share the same name (only velocity/round-robin tokens may differ).\n\n' ..
        'Reference: "%s"\n\nConflicting file(s):\n', pad, parsed[files[1]].base_id)
      for _, path in ipairs(files) do
        local bn = path:match('[^/\\]+$') or path
        msg = msg .. '  ' .. bn .. '   (base: "' .. parsed[path].base_id .. '")\n'
      end
      msg = msg .. '\nNothing was changed. Fix the filenames and try again.'
      reaper.MB(msg, 'Drumsamples → RS5k', 0)
      return
    end
  end

  -- Step 1: split into pad-driven files and keyword-category files
  local nonpad_files = {}
  for _, path in ipairs(all_files) do
    if not parsed[path].pad then table.insert(nonpad_files, path) end
  end

  -- Step 2: category detection on non-pad files (unchanged keyword matching)
  local groups, unmatched = {}, {}
  for _, path in ipairs(nonpad_files) do
    local basename = path:match('[^/\\]+$') or path
    local stem = basename:gsub('%.[^%.]+$', '')
    local entry = detect_category(stem)
    if entry then
      local eidx
      for i, e in ipairs(DRUM_MAPPING) do if e == entry then eidx = i; break end end
      if not groups[eidx] then groups[eidx] = { entry = entry, files = {} } end
      table.insert(groups[eidx].files, path)
    else
      table.insert(unmatched, path)
    end
  end

  reaper.Undo_BeginBlock()
  clear_rs5k_instances(track)

  local total_rs5k, total_files = 0, 0
  local overflow_groups = {}  -- { files = {...}, name = ... } spilling to garbage notes

  -- Step 3: within each category, group files into instruments (same base
  -- identity once vel/rr tokens are ignored) and distribute one per note.
  for _, group in pairs(groups) do
    local entry = group.entry
    local subgroups, sub_order = {}, {}
    for _, path in ipairs(group.files) do
      local key = parsed[path].base_key
      if not subgroups[key] then subgroups[key] = { files = {}, name = parsed[path].base_id }; table.insert(sub_order, key) end
      table.insert(subgroups[key].files, path)
    end
    table.sort(sub_order)

    -- pad tags have priority: notes taken by a padN are skipped, and an
    -- instrument left without a note spills to the overflow range.
    local notes = {}
    for _, n in ipairs(entry.notes) do
      if not pad_taken[n] then table.insert(notes, n) end
    end
    -- instruments that would have had a note without the pads
    displaced = displaced + math.max(0, math.min(#sub_order, #entry.notes) - #notes)
    for i, key in ipairs(sub_order) do
      local sg = subgroups[key]
      if i <= #notes then
        local created = build_drum_group(track, notes[i], sg.files, parsed, sg.name)
        total_rs5k = total_rs5k + created
        total_files = total_files + #sg.files
      else
        table.insert(overflow_groups, sg)
      end
    end
  end

  -- Step 4: unrecognized files also grouped into instruments before spilling
  -- to garbage notes.
  do
    local subgroups, sub_order = {}, {}
    for _, path in ipairs(unmatched) do
      local key = parsed[path].base_key
      if not subgroups[key] then subgroups[key] = { files = {}, name = parsed[path].base_id }; table.insert(sub_order, key) end
      table.insert(subgroups[key].files, path)
    end
    table.sort(sub_order)
    for _, key in ipairs(sub_order) do
      table.insert(overflow_groups, subgroups[key])
    end
  end

  -- Step 5: overflow groups (too many instruments for their category, plus
  -- fully unrecognized files) → notes above the GM drum range (82-127).
  local GARBAGE_START = 82
  local garbage_note = GARBAGE_START
  local placed_overflow = 0
  local last_garbage = GARBAGE_START
  for _, sg in ipairs(overflow_groups) do
    while garbage_note <= 127 and pad_taken[garbage_note] do garbage_note = garbage_note + 1 end
    if garbage_note > 127 then break end
    last_garbage = garbage_note
    local created = build_drum_group(track, garbage_note, sg.files, parsed, sg.name)
    total_rs5k  = total_rs5k  + created
    total_files = total_files + #sg.files
    garbage_note = garbage_note + 1
    placed_overflow = placed_overflow + 1
  end

  -- Step 6: pad-driven instruments → fixed note 36 + (padN - 1)
  for _, pad in ipairs(pad_order) do
    local files = pad_groups[pad]
    local note = 36 + (pad - 1)
    if note <= 127 then
      local created = build_drum_group(track, note, files, parsed, parsed[files[1]].base_id)
      total_rs5k  = total_rs5k  + created
      total_files = total_files + #files
    end
  end

  reaper.Undo_EndBlock('Drumsamples → RS5k', -1)
  reaper.UpdateArrange()

  local msg = string.format('%d RS5k instance(s), %d sample(s) loaded.', total_rs5k, total_files)
  if displaced > 0 then
    msg = msg .. string.format('\n%d instrument(s) moved off a note used by a pad tag (pad tags have priority).', displaced)
  end
  if #overflow_groups > 0 then
    msg = msg .. string.format('\n%d instrument(s) mapped to notes %d-%d (overflow / unrecognized).',
      placed_overflow, GARBAGE_START, last_garbage)
    if #overflow_groups > placed_overflow then
      msg = msg .. string.format('\n%d instrument(s) could not be mapped (note range full).',
        #overflow_groups - placed_overflow)
    end
  end
  reaper.MB(msg, 'Drumsamples → RS5k', 0)
end

main()
