-- @description Render a VST track's note-named items and map them to a new RS5k track
-- @author dissofiddle
-- @version 0.2
-- @about
--   Automates "sample a VST instrument": select a track whose items are
--   already placed and named by note (see the included track template),
--   with a VST instrument loaded on it. This script:
--     1. Renders every item on the selected track to audio ($track_$item
--        filenames), using the same note/velocity/round-robin auto-detect as
--        multisamples_to_rs5k.lua / multisamples_to_sfz.lua.
--     2. Creates a new track directly below the sampled track and maps the
--        rendered samples to RS5k instances on it.
--     3. Writes a SFZ file next to the RS5k instances (same zones/opcodes as
--        multisamples_to_sfz.lua) and saves the rendered samples alongside it
--        in a subfolder named after the SFZ (besh.sfz -> besh/, always, no
--        prompt) — the render output IS that subfolder, so no extra copy.
--
--   Item insertion is NOT automated — place and name your MIDI items first
--   (e.g. with a track template from track_templates/), then run this on
--   that track.
--
--   CAUTION — NOT YET VERIFIED IN REAL REAPER:
--   RENDER_ACTION_ID below (the action that renders to disk using the
--   settings this script configures, without opening the Render dialog) was
--   found via web search, not confirmed against the real Action List.
--   Before running this for real: Actions > Show action list, filter
--   "render", find "Render project, using the most recent render settings"
--   (or a "no dialog" / "auto-close" variant) and fix the constant below if
--   it differs. If the ID is wrong, this script fails cleanly (the expected
--   rendered files never appear, see render_items below) rather than
--   silently doing the wrong thing.

for key in pairs(reaper) do _G[key] = reaper[key] end

local IS_WIN = reaper.GetOS():find('Win') ~= nil
local SEP    = IS_WIN and '\\' or '/'

-- See the big caution note above.
local RENDER_ACTION_ID = 42230

-- ---------------------------------------------------------------------------
-- Note string <-> MIDI
-- ---------------------------------------------------------------------------
local NOTE_MAP   = { C=0,D=2,E=4,F=5,G=7,A=9,B=11, c=0,d=2,e=4,f=5,g=7,a=9,b=11 }
local NOTE_NAMES = {'C','C#','D','D#','E','F','F#','G','G#','A','A#','B'}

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

local function midi_to_note(n)
  n = math.floor(n + 0.5)
  return NOTE_NAMES[(n % 12) + 1] .. (math.floor(n / 12) - 1)
end

-- ---------------------------------------------------------------------------
-- Filename detection (identical to multisamples_to_rs5k.lua / _to_sfz.lua —
-- duplicated here per this repo's convention of standalone scripts with no
-- shared module).
-- ---------------------------------------------------------------------------
local VEL_PREFIXES = { v=true, vel=true, l=true }
local RR_PREFIXES  = { rr=true }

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

local function extract_candidates(base)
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

local function auto_detect(file_paths)
  local entries = {}
  for _, path in ipairs(file_paths) do
    local fname = path:match('[/\\]([^/\\]+)$') or path
    local base  = fname:gsub('%.[^%.]+$', '')
    local notes, numbers = extract_candidates(base)
    table.insert(entries, { path=path, fname=fname, base=base, notes=notes, numbers=numbers })
  end

  local max_note_occ = 0
  for _, e in ipairs(entries) do if #e.notes > max_note_occ then max_note_occ = #e.notes end end

  local note_rank = nil
  for rank = 1, max_note_occ do
    local midi_values, all_have = {}, true
    for _, e in ipairs(entries) do
      if e.notes[rank] then midi_values[e.notes[rank].midi] = true else all_have = false end
    end
    local n_unique = 0
    for _ in pairs(midi_values) do n_unique = n_unique + 1 end
    if all_have and n_unique > 1 then note_rank = rank; break end
  end

  if not note_rank then
    local best_unique = 1
    for rank = 1, max_note_occ do
      local midi_values = {}
      for _, e in ipairs(entries) do if e.notes[rank] then midi_values[e.notes[rank].midi] = true end end
      local n_unique = 0
      for _ in pairs(midi_values) do n_unique = n_unique + 1 end
      if n_unique > best_unique then best_unique = n_unique; note_rank = rank end
    end
  end

  if not note_rank then
    local max_num_occ = 0
    for _, e in ipairs(entries) do if #e.numbers > max_num_occ then max_num_occ = #e.numbers end end
    for rank = 1, max_num_occ do
      local vals, all_have = {}, true
      for _, e in ipairs(entries) do
        local ne = e.numbers[rank]
        if ne and ne.kind == 'bare' then
          if ne.val >= 0 and ne.val <= 127 then vals[ne.val] = true else all_have = false end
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

  if not note_rank then
    for rank = 1, max_note_occ do
      local midi_values, all_have = {}, true
      for _, e in ipairs(entries) do
        if e.notes[rank] then midi_values[e.notes[rank].midi] = true else all_have = false end
      end
      local n_unique = 0
      for _ in pairs(midi_values) do n_unique = n_unique + 1 end
      if all_have and n_unique == 1 then note_rank = rank; break end
    end
  end

  if not note_rank then
    local max_num_occ = 0
    for _, e in ipairs(entries) do if #e.numbers > max_num_occ then max_num_occ = #e.numbers end end
    for rank = 1, max_num_occ do
      local vals, all_have = {}, true
      for _, e in ipairs(entries) do
        local ne = e.numbers[rank]
        if ne and ne.kind == 'bare' and ne.val >= 0 and ne.val <= 127 then vals[ne.val] = true
        else all_have = false end
      end
      local n_unique = 0
      for _ in pairs(vals) do n_unique = n_unique + 1 end
      if all_have and n_unique == 1 then
        for _, e in ipairs(entries) do
          local ne = e.numbers[rank]
          e.notes[1] = { str=ne.str, midi=ne.val, s=ne.s, e=ne.e }
        end
        note_rank = 1; break
      end
    end
  end

  if not note_rank then
    local ret, input = reaper.GetUserInputs('Sample track -> RS5k', 1,
      'No note found in filenames -- root note for all files (e.g. C3, or MIDI number):', 'C3')
    if not ret then return nil, 'Cancelled.' end
    local midi = note_to_midi(input:match('^%s*(.-)%s*$'))
    if not midi or midi < 0 or midi > 127 then
      return nil, 'Invalid root note: "' .. input .. '"'
    end
    for _, e in ipairs(entries) do e.notes[1] = { str=input, midi=midi, s=1, e=0 } end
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

  table.sort(results, function(a,b)
    if a.note ~= b.note then return a.note < b.note end
    if (a.vel or 0) ~= (b.vel or 0) then return (a.vel or 0) < (b.vel or 0) end
    return (a.rr or 0) < (b.rr or 0)
  end)

  local any_vel, any_rr = false, false
  for _, r in ipairs(results) do
    if r.vel then any_vel = true end
    if r.rr  then any_rr  = true end
  end

  local report = string.format('Rendered and detected %d file(s):\n\n', #file_paths)
  report = report .. '  Velocity: ' .. (any_vel and 'detected (v/vel/l tokens)' or 'not detected, full range [0-127]') .. '\n'
  report = report .. '  Round-robin: ' .. (any_rr and 'detected (rr tokens)' or 'not detected') .. '\n'
  if #failed > 0 then
    report = report .. string.format('  Skipped: %d file(s)\n', #failed)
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
-- Zone math (identical to multisamples_to_rs5k.lua / _to_sfz.lua)
-- ---------------------------------------------------------------------------
local function is_layer_mode(vel_vals)
  for i, v in ipairs(vel_vals) do if v ~= i then return false end end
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

local function zones_for(sorted_vals, lo_floor, hi_ceil)
  local z, n = {}, #sorted_vals
  for i, v in ipairs(sorted_vals) do
    local lo = (i==1) and lo_floor or math.ceil((sorted_vals[i-1]+v)/2)
    local hi = (i==n) and hi_ceil  or (math.ceil((v+sorted_vals[i+1])/2) - 1)
    z[v] = { lo=lo, hi=hi }
  end
  return z
end

-- Equal-width bands over [0,127] for N distinct values. Used both for RS5k's
-- FILE-list-equivalent split and for the SFZ writer's layer/balanced mode.
local function even_split_zones(sorted_vals)
  local z, n = {}, #sorted_vals
  for i, v in ipairs(sorted_vals) do
    local lo = math.floor((i - 1) * 128 / n)
    local hi = (i == n) and 127 or (math.floor(i * 128 / n) - 1)
    z[v] = { lo=lo, hi=hi }
  end
  return z
end

local function vel_zones_from_values(sorted_vels)
  local z = {}
  for i, v in ipairs(sorted_vels) do
    z[v] = { lo = (i == 1) and 0 or (sorted_vels[i-1] + 1), hi = v }
  end
  return z
end

-- note_zones: { [note] = {lo,hi} }. vel_zones: { [note] = { [vel] = {lo,hi} } }
-- (vel_zones is for the SFZ writer only -- RS5k instance creation below
-- recomputes velocity zones itself per note group, same as
-- multisamples_to_rs5k.lua).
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
      vel_zones[note] = use_uniform and even_split_zones(vels) or vel_zones_from_values(vels)
    end
  end
  return note_zones, vel_zones
end

-- ---------------------------------------------------------------------------
-- RS5k instance creation (identical to multisamples_to_rs5k.lua)
-- ---------------------------------------------------------------------------
local function add_rs5k(track, path, lokey, hikey, lovel, hivel, pitch_keycenter, rr_index, rr_count)
  local fx = reaper.TrackFX_AddByName(track, 'ReaSamplOmatic5000 (Cockos)', false, -1)
  if fx < 0 then return end

  reaper.TrackFX_SetNamedConfigParm(track, fx, 'FILE0', path)
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'DONE',  '')
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'MODE',  2)
  local fname = path:match('[/\\]([^/\\]+)$') or path
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'renamed_name', fname:gsub('%.[^%.]+$',''))

  local function pitch_norm(note)
    local semi = math.max(-80, math.min(80, note - pitch_keycenter))
    return (semi + 80) / 160
  end

  reaper.TrackFX_SetParamNormalized(track, fx,  2, 0.5)
  reaper.TrackFX_SetParamNormalized(track, fx,  3, lokey / 127)
  reaper.TrackFX_SetParamNormalized(track, fx,  4, hikey / 127)
  reaper.TrackFX_SetParamNormalized(track, fx,  5, pitch_norm(lokey))
  reaper.TrackFX_SetParamNormalized(track, fx,  6, pitch_norm(hikey))
  reaper.TrackFX_SetParamNormalized(track, fx,  9, 0)
  reaper.TrackFX_SetParamNormalized(track, fx, 11, 1)
  reaper.TrackFX_SetParamNormalized(track, fx, 12, 0)
  reaper.TrackFX_SetParamNormalized(track, fx, 17, lovel / 127)
  reaper.TrackFX_SetParamNormalized(track, fx, 18, hivel / 127)
  if rr_index and rr_count and rr_count > 1 then
    reaper.TrackFX_SetParamNormalized(track, fx, 19, 1 / (rr_count - rr_index + 1))
    reaper.TrackFX_SetParamNormalized(track, fx, 20, 1)
    reaper.TrackFX_SetParamNormalized(track, fx, 21, 1)
  end
  reaper.TrackFX_SetOpen(track, fx, false)
end

local function add_rs5k_filelist(track, paths, lokey, hikey, pitch_keycenter)
  local fx = reaper.TrackFX_AddByName(track, 'ReaSamplOmatic5000 (Cockos)', false, -1)
  if fx < 0 then return end

  for i, path in ipairs(paths) do
    reaper.TrackFX_SetNamedConfigParm(track, fx, 'FILE' .. (i - 1), path)
  end
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'DONE', '')
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'MODE', 2)

  local fname = (paths[1]:match('[/\\]([^/\\]+)$') or paths[1]):gsub('%.[^%.]+$', '')
  fname = fname:gsub('[_%-]?[VvLl]e?l?%d+', ''):gsub('[_%-]+$', '')
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'renamed_name', fname)

  local function pitch_norm(note)
    local semi = math.max(-80, math.min(80, note - pitch_keycenter))
    return (semi + 80) / 160
  end

  reaper.TrackFX_SetParamNormalized(track, fx,  2, 0.5)
  reaper.TrackFX_SetParamNormalized(track, fx,  3, lokey / 127)
  reaper.TrackFX_SetParamNormalized(track, fx,  4, hikey / 127)
  reaper.TrackFX_SetParamNormalized(track, fx,  5, pitch_norm(lokey))
  reaper.TrackFX_SetParamNormalized(track, fx,  6, pitch_norm(hikey))
  reaper.TrackFX_SetParamNormalized(track, fx,  9, 0)
  reaper.TrackFX_SetParamNormalized(track, fx, 11, 1)
  reaper.TrackFX_SetParamNormalized(track, fx, 12, 0)
  reaper.TrackFX_SetParamNormalized(track, fx, 17, 0)
  reaper.TrackFX_SetParamNormalized(track, fx, 18, 1)
  reaper.TrackFX_SetOpen(track, fx, false)
end

local function build_note_instances(track, note, samples_at_note, lokey, hikey, vel_mode)
  local any_rr = false
  for _, s in ipairs(samples_at_note) do if s.rr then any_rr = true; break end end

  if not any_rr then
    if vel_mode == 'layer' or vel_mode == 'balanced' then
      local group = {}
      for _, s in ipairs(samples_at_note) do table.insert(group, s) end
      table.sort(group, function(a, b) return (a.vel or 0) < (b.vel or 0) end)
      local paths = {}
      for _, s in ipairs(group) do table.insert(paths, s.path) end
      add_rs5k_filelist(track, paths, lokey, hikey, note)
    else
      local vals, seen = {}, {}
      for _, s in ipairs(samples_at_note) do
        if s.vel and not seen[s.vel] then seen[s.vel] = true; table.insert(vals, s.vel) end
      end
      table.sort(vals)
      local zones = (#vals > 0) and vel_zones_from_values(vals) or nil
      for _, s in ipairs(samples_at_note) do
        local lovel, hivel = 0, 127
        if zones and s.vel and zones[s.vel] then lovel, hivel = zones[s.vel].lo, zones[s.vel].hi end
        add_rs5k(track, s.path, lokey, hikey, lovel, hivel, note)
      end
    end
    return
  end

  local buckets, vel_order = {}, {}
  for _, s in ipairs(samples_at_note) do
    local key = s.vel or false
    if buckets[key] == nil then buckets[key] = {}; table.insert(vel_order, key) end
    table.insert(buckets[key], s)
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

  for _, vkey in ipairs(vel_order) do
    local bucket = buckets[vkey]
    local vz = zones[vkey]
    table.sort(bucket, function(a, b) return (a.rr or 0) < (b.rr or 0) end)
    if #bucket == 1 then
      add_rs5k(track, bucket[1].path, lokey, hikey, vz.lo, vz.hi, note)
    else
      for i, s in ipairs(bucket) do
        add_rs5k(track, s.path, lokey, hikey, vz.lo, vz.hi, note, i, #bucket)
      end
    end
  end
end

-- ---------------------------------------------------------------------------
-- SFZ writing (identical to multisamples_to_sfz.lua, minus the copy-samples
-- prompt -- samples are already written straight into the besh/ subfolder by
-- the render step, see render_items below).
-- ---------------------------------------------------------------------------
local function write_note_regions(lines, note, nz, samples_at_note, vel_zones, sample_map)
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
      table.insert(lines, 'sample=' .. sample_map[s.path])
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
-- Item selection helpers
-- ---------------------------------------------------------------------------
local function deselect_all_items()
  for i = reaper.CountMediaItems(0) - 1, 0, -1 do
    reaper.SetMediaItemInfo_Value(reaper.GetMediaItem(0, i), 'B_UISEL', 0)
  end
end

local function select_track_items(track)
  local items = {}
  for i = 0, reaper.CountTrackMediaItems(track) - 1 do
    local item = reaper.GetTrackMediaItem(track, i)
    reaper.SetMediaItemInfo_Value(item, 'B_UISEL', 1)
    table.insert(items, item)
  end
  return items
end

-- ---------------------------------------------------------------------------
-- Render: configure project render settings to render the given track's
-- items (one file per item, $track_$item naming) into out_dir, trigger the
-- render, and return the list of produced file paths.
--
-- RENDER_FILE / RENDER_PATTERN / RENDER_BOUNDSFLAG are documented ReaScript
-- project-info keys. RENDER_SETTINGS is a bitmask; bit 32 (&32) selects
-- "selected media items" and bit (4<<16) forces a single combined file when
-- rendering selected items -- left clear here for one file per item. This
-- combination is inferred from the docs, not independently verified against
-- a real render yet.
-- ---------------------------------------------------------------------------
local function render_items(track, out_dir)
  local proj = 0

  local _, prev_file     = reaper.GetSetProjectInfo_String(proj, 'RENDER_FILE', '', false)
  local _, prev_pattern  = reaper.GetSetProjectInfo_String(proj, 'RENDER_PATTERN', '', false)
  local prev_bounds      = reaper.GetSetProjectInfo(proj, 'RENDER_BOUNDSFLAG', 0, false)
  local prev_settings    = reaper.GetSetProjectInfo(proj, 'RENDER_SETTINGS', 0, false)

  local prev_selected = {}
  for i = 0, reaper.CountSelectedMediaItems(0) - 1 do
    table.insert(prev_selected, reaper.GetSelectedMediaItem(0, i))
  end

  deselect_all_items()
  select_track_items(track)

  reaper.GetSetProjectInfo_String(proj, 'RENDER_FILE', out_dir, true)
  reaper.GetSetProjectInfo_String(proj, 'RENDER_PATTERN', '$track_$item', true)
  reaper.GetSetProjectInfo(proj, 'RENDER_BOUNDSFLAG', 4, true)  -- 4 = selected media items
  reaper.GetSetProjectInfo(proj, 'RENDER_SETTINGS', 32, true)   -- &32 selected items, single-file bit clear

  local _, targets = reaper.GetSetProjectInfo_String(proj, 'RENDER_TARGETS', '', false)

  reaper.Main_OnCommand(RENDER_ACTION_ID, 0)

  -- Restore the project's previous render settings and item selection so
  -- this script doesn't silently change what "render with last settings"
  -- does for the user afterwards.
  reaper.GetSetProjectInfo_String(proj, 'RENDER_FILE', prev_file, true)
  reaper.GetSetProjectInfo_String(proj, 'RENDER_PATTERN', prev_pattern, true)
  reaper.GetSetProjectInfo(proj, 'RENDER_BOUNDSFLAG', prev_bounds, true)
  reaper.GetSetProjectInfo(proj, 'RENDER_SETTINGS', prev_settings, true)
  deselect_all_items()
  for _, item in ipairs(prev_selected) do reaper.SetMediaItemInfo_Value(item, 'B_UISEL', 1) end

  if not targets or targets == '' then return {} end
  local files = {}
  for path in targets:gmatch('[^;]+') do
    -- Poll briefly: Main_OnCommand's render may or may not be synchronous
    -- (unconfirmed) -- wait for each expected file to actually appear.
    local waited = 0
    while not reaper.file_exists(path) and waited < 5000 do
      reaper.defer(function() end)
      waited = waited + 50
    end
    if reaper.file_exists(path) then table.insert(files, path) end
  end
  return files
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
local function main()
  local track = reaper.GetSelectedTrack(0, 0)
  if not track then
    reaper.MB('Select the track to sample first.', 'Sample track -> RS5k', 0)
    return
  end
  if reaper.CountTrackMediaItems(track) == 0 then
    reaper.MB('No items on the selected track.', 'Sample track -> RS5k', 0)
    return
  end

  local _, track_name = reaper.GetTrackName(track)

  -- 1. Output SFZ path
  local sfz_path
  if reaper.APIExists('JS_Dialog_BrowseForSaveFile') then
    local ok, path = reaper.JS_Dialog_BrowseForSaveFile(
      'Save SFZ', '', (track_name ~= '' and track_name or 'samples') .. '.sfz',
      'SFZ files (.sfz)\0*.sfz\0All files\0*.*\0')
    if not ok or path == '' then return end
    sfz_path = path
  else
    local ok, path = reaper.GetUserInputs(
      'Sample track -> RS5k', 1, 'Output path (.sfz):,extrawidth=500', '')
    if not ok or path == '' then return end
    sfz_path = path:match('^%s*(.-)%s*$')
  end
  if not sfz_path:lower():match('%.sfz$') then sfz_path = sfz_path .. '.sfz' end

  local sfz_dir = (sfz_path:match('^(.*[/\\])') or './'):gsub('[/\\]$', '')
  local sub_name = sfz_path:match('([^/\\]+)%.sfz$') or sfz_path:match('([^/\\]+)$')
  local sub_dir  = sfz_dir .. SEP .. sub_name
  reaper.RecursiveCreateDirectory(sub_dir, 0)

  -- 2. Render the track's items straight into the samples subfolder
  local rendered = render_items(track, sub_dir)
  if #rendered == 0 then
    reaper.MB('Render produced no files.\n\n' ..
      'Check RENDER_ACTION_ID at the top of this script against your ' ..
      'Action List (Actions > Show action list, filter "render").',
      'Sample track -> RS5k', 0)
    return
  end

  -- 3. Auto-detect
  local samples, report = auto_detect(rendered)
  if not samples then
    reaper.MB('Detection failed:\n\n' .. report, 'Sample track -> RS5k', 0)
    return
  end

  -- 4. Velocity mode (for RS5k instance creation, same logic as
  --    multisamples_to_rs5k.lua)
  local vel_mode = 'none'
  local vel_by_note = {}
  for _, s in ipairs(samples) do
    if s.vel then
      vel_by_note[s.note] = vel_by_note[s.note] or {}
      local seen = false
      for _, v in ipairs(vel_by_note[s.note]) do if v == s.vel then seen = true; break end end
      if not seen then table.insert(vel_by_note[s.note], s.vel) end
    end
  end
  for note in pairs(vel_by_note) do table.sort(vel_by_note[note]) end
  local ref_vels = nil
  for _, s in ipairs(samples) do
    if s.vel and vel_by_note[s.note] then ref_vels = vel_by_note[s.note]; break end
  end
  if ref_vels then
    if is_layer_mode(ref_vels) then vel_mode = 'layer'
    elseif is_balanced(ref_vels) then vel_mode = 'balanced'
    else vel_mode = 'unbalanced' end
  end

  -- 5. Confirm
  report = report .. string.format('\nNew track: "%s (RS5k)"\nSFZ: %s\n', track_name, sfz_path)
  local confirmed = reaper.MB(report .. '\nProceed?', 'Sample track -> RS5k', 4)
  if confirmed ~= 6 then return end

  -- 6. Build zones
  local note_zones, vel_zones = build_zones(samples)

  reaper.Undo_BeginBlock()

  -- 7. New track directly below the sampled one
  local src_idx = reaper.GetMediaTrackInfo_Value(track, 'IP_TRACKNUMBER')  -- 1-based
  reaper.InsertTrackAtIndex(src_idx, true)
  local new_track = reaper.GetTrack(0, src_idx)
  reaper.GetSetMediaTrackInfo_String(new_track, 'P_NAME', (track_name ~= '' and track_name or 'Sampled') .. ' (RS5k)', true)
  reaper.TrackList_AdjustWindows(false)

  -- 8. RS5k instances
  local by_note, unique_notes, seen_notes = {}, {}, {}
  for _, s in ipairs(samples) do
    if not seen_notes[s.note] then seen_notes[s.note] = true; table.insert(unique_notes, s.note) end
    by_note[s.note] = by_note[s.note] or {}
    table.insert(by_note[s.note], s)
  end
  table.sort(unique_notes)

  for _, note in ipairs(unique_notes) do
    local nz = note_zones[note]
    if nz then build_note_instances(new_track, note, by_note[note], nz.lo, nz.hi, vel_mode) end
  end

  -- 9. SFZ (samples already sit in sub_dir, which IS where they were
  --    rendered -- no copy step, just a relative path per sample)
  local sample_map = {}
  for _, s in ipairs(samples) do
    if not sample_map[s.path] then
      sample_map[s.path] = sub_name .. '/' .. (s.path:match('[^/\\]+$') or s.path)
    end
  end

  local lines = { '// Generated by sample_track_from_items.lua', '' }
  local count = 0
  for _, note in ipairs(unique_notes) do
    local nz = note_zones[note]
    if nz then count = count + write_note_regions(lines, note, nz, by_note[note], vel_zones, sample_map) end
  end

  local f = io.open(sfz_path, 'w')
  if f then
    f:write(table.concat(lines, '\n'))
    f:close()
  end

  reaper.Undo_EndBlock('Sample track -> RS5k', -1)
  reaper.UpdateArrange()

  reaper.MB(string.format('%d sample(s) mapped on "%s (RS5k)".\nSFZ: %s',
    count, track_name, sfz_path), 'Sample track -> RS5k', 0)
end

main()
