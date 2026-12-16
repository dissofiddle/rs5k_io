-- @description Create SFZ from drum kit samples
-- @author dissofiddle
-- @version 0.5
-- @about
--   Scans a folder for drum samples, detects instrument type from filenames,
--   and writes a SFZ file. No track needed, no RS5k instances created.
--
--   After choosing the output path, asks whether to save copies of the
--   referenced sample files into a subfolder next to the SFZ (named after
--   the SFZ's own basename, e.g. besh.sfz -> besh/) — makes the export
--   self-contained and portable. Declining keeps the original behavior
--   (paths written relative to the SFZ, using ../ when needed; absolute only across different drives).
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
--   script before anything is written.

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

-- Drum filenames don't encode a note-by-letter (note comes from the category
-- keyword or the pad token), so there's no note/digit collision to resolve —
-- just classify every digit run directly.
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
-- Write <region> entries for one instrument group (a set of files sharing
-- the same base identity) at a fixed note. Velocity zones are always
-- explicit (SFZ has no FILE-list auto-split like RS5k). Samples sharing the
-- same velocity zone get seq_position/seq_length (round-robin) whenever any
-- of them carries a round-robin token.
-- ---------------------------------------------------------------------------
local function write_drum_group(lines, note, files, parsed, sfz_dir, sample_map)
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

  local zones = {}
  if #vel_list == 0 then
    zones[false] = { lo = 0, hi = 127 }
  elseif vel_mode == 'unbalanced' then
    zones = vel_zones_from_values(vel_list)
  else
    zones = even_split_zones(vel_list)
  end

  local buckets, vel_order = {}, {}
  for _, path in ipairs(files) do
    local key = parsed[path].vel or false
    if not buckets[key] then buckets[key] = {}; table.insert(vel_order, key) end
    table.insert(buckets[key], path)
  end
  table.sort(vel_order, function(a, b)
    if a == false then return true end
    if b == false then return false end
    return a < b
  end)

  local count = 0
  for _, vkey in ipairs(vel_order) do
    local bucket = buckets[vkey]
    local vz = zones[vkey]
    if any_rr then
      table.sort(bucket, function(a, b) return (parsed[a].rr or 0) < (parsed[b].rr or 0) end)
    end
    local n = #bucket
    for i, path in ipairs(bucket) do
      table.insert(lines, '<region>')
      table.insert(lines, 'sample=' .. (sample_map[path] or make_relative(path, sfz_dir)))
      table.insert(lines, string.format('lokey=%d hikey=%d', note, note))
      table.insert(lines, 'pitch_keycenter=' .. note)
      table.insert(lines, string.format('lovel=%d hivel=%d', vz.lo, vz.hi))
      -- RS5k instances made by rs5k_io have no velocity→volume sensitivity
      -- ("gain for minimum velocity" = 0 dB); SFZ's default is 100.
      table.insert(lines, 'amp_veltrack=0')
      table.insert(lines, 'loop_mode=one_shot')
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
    local ret, folder_input = ask_folder('Drumsamples → SFZ', 'Drum kit folder path')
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

  -- 3. Parse every file
  local parsed = {}
  for _, path in ipairs(all_files) do
    local basename = path:match('[^/\\]+$') or path
    local stem = basename:gsub('%.[^%.]+$', '')
    parsed[path] = parse_stem(stem)
  end

  -- 4. Pad naming-conflict validation, BEFORE writing anything. Files
  -- sharing the same padN must have the same base identity — anything else
  -- is a naming mistake, and we abort rather than guess.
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
    local group_files = pad_groups[pad]
    local ref_key = parsed[group_files[1]].base_key
    local conflicts = {}
    for _, path in ipairs(group_files) do
      if parsed[path].base_key ~= ref_key then table.insert(conflicts, path) end
    end
    if #conflicts > 0 then
      local msg = string.format(
        'Naming conflict on "pad%d": files sharing the same pad number must ' ..
        'otherwise share the same name (only velocity/round-robin tokens may differ).\n\n' ..
        'Reference: "%s"\n\nConflicting file(s):\n', pad, parsed[group_files[1]].base_id)
      for _, path in ipairs(group_files) do
        local bn = path:match('[^/\\]+$') or path
        msg = msg .. '  ' .. bn .. '   (base: "' .. parsed[path].base_id .. '")\n'
      end
      msg = msg .. '\nNothing was written. Fix the filenames and try again.'
      reaper.MB(msg, 'Drumsamples → SFZ', 0)
      return
    end
  end

  -- 5. Split into pad-driven files and keyword-category files
  local nonpad_files = {}
  for _, path in ipairs(all_files) do
    if not parsed[path].pad then table.insert(nonpad_files, path) end
  end

  -- 6. Category detection on non-pad files (unchanged keyword matching)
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

  -- 7. Output path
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

  -- 8. Optionally copy referenced samples into a subfolder next to the SFZ
  local sample_map = maybe_copy_samples(sfz_path, sfz_dir, all_files)

  -- 9. Build regions: category instruments -> their notes, overflow ->
  -- garbage notes, pad-driven instruments -> fixed notes.
  local lines = { '// Generated by drumsamples_to_sfz.lua', '' }
  local total_regions = 0
  local overflow_groups = {}

  for eidx = 1, #DRUM_MAPPING do
    local group = groups[eidx]
    if group then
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
          total_regions = total_regions + write_drum_group(lines, notes[i], sg.files, parsed, sfz_dir, sample_map)
        else
          table.insert(overflow_groups, sg)
        end
      end
    end
  end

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

  local GARBAGE_START = 82
  local garbage_note = GARBAGE_START
  local placed_overflow = 0
  local last_garbage = GARBAGE_START
  for _, sg in ipairs(overflow_groups) do
    while garbage_note <= 127 and pad_taken[garbage_note] do garbage_note = garbage_note + 1 end
    if garbage_note > 127 then break end
    last_garbage = garbage_note
    total_regions = total_regions + write_drum_group(lines, garbage_note, sg.files, parsed, sfz_dir, sample_map)
    garbage_note = garbage_note + 1
    placed_overflow = placed_overflow + 1
  end

  for _, pad in ipairs(pad_order) do
    local group_files = pad_groups[pad]
    local note = 36 + (pad - 1)
    if note <= 127 then
      total_regions = total_regions + write_drum_group(lines, note, group_files, parsed, sfz_dir, sample_map)
    end
  end

  local f = io.open(sfz_path, 'w')
  if not f then
    reaper.MB('Cannot write:\n' .. sfz_path, 'Drumsamples → SFZ', 0)
    return
  end
  f:write(table.concat(lines, '\n'))
  f:close()

  local msg = string.format('%d region(s) written.\n%s', total_regions, sfz_path)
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
  reaper.MB(msg, 'Drumsamples → SFZ', 0)
end

main()
