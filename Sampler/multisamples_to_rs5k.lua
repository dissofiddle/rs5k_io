-- @description Auto-map samples to ReaSamplOmatic5000 instances
-- @author dissofiddle
-- @version 0.10
-- @about
--   Auto-detects note, velocity, and round-robin in filenames, with no
--   separator required for the note (underscore, space, camelCase, or none).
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
--   Velocity modes (based on the set of detected velocity values):
--     Layer indices (vel1, vel2…) or balanced values (vel42, vel85, vel127):
--       samples loaded as a FILE list per note zone (RS5k splits evenly),
--       unless round-robin is also present, in which case explicit
--       equal-width velocity zones are used instead (FILE list cannot
--       express round-robin).
--     Custom/unbalanced ranges (vel40, vel100, vel127): separate RS5k
--       instance per layer, velocity value = upper bound of its zone.
--
--   Round-robin: samples sharing the same note (and velocity zone, if any)
--   that differ only by their rr token become separate RS5k instances with
--   a probability chain (1/N, 1/(N-1)… 1), round-robin mode on, and
--   "filter played notes" on.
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
-- Note string → MIDI  (ex: "C4"→60, "D#3"→51, "Bb-1"→10, "60"→60)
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

-- ---------------------------------------------------------------------------
-- Velocity / round-robin keyword prefixes (no separator required, but the
-- full contiguous letter run before the digits must match exactly — see
-- classify_prefix below).
-- ---------------------------------------------------------------------------
local VEL_PREFIXES = { v=true, vel=true, l=true }
local RR_PREFIXES  = { rr=true }

-- ---------------------------------------------------------------------------
-- Classify the digit run starting at `digit_start` in `base` by the letter
-- run immediately preceding it.
--
-- If that run contains a lowercase→uppercase transition (camelCase, e.g.
-- "snareVel1"), only the text from the LAST such transition onward is
-- checked ("Vel" → vel). Otherwise the WHOLE run must match a keyword
-- exactly — "vel1" or "snare_vel1" match, but a fully glued lowercase run
-- like "pianovel1" does not (kept as 'bare': no reliable way to tell where
-- one word ends and the keyword begins without a separator or case cue).
--
-- Returns kind ('vel' | 'rr' | 'bare') and the token's start position
-- (includes the prefix letters for 'vel'/'rr', or just the digits for
-- 'bare').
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
--
-- Returns:
--   notes   = ordered list of { str, midi, s, e }
--   numbers = ordered list of { str, val, s, e, kind }  -- kind: 'bare'|'vel'|'rr'
-- ---------------------------------------------------------------------------
local function extract_candidates(base)
  -- Pass 1: classify every digit run by keyword prefix, independent of
  -- notes. This must happen first so e.g. a "d1" that's really part of a
  -- vel/rr token elsewhere never gets mistaken for note D1 (in practice this
  -- mostly matters for drum "pad" tokens in the drums script, but the same
  -- extraction is shared logic here for consistency).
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
--
-- Returns: results, report  or  nil, error_message
--   results = sorted list of { path, note (midi int), vel (int|nil), rr (int|nil) }
--   report  = confirmation text
-- ---------------------------------------------------------------------------
local function auto_detect(file_paths)

  local entries = {}
  for _, path in ipairs(file_paths) do
    local fname = path:match('[/\\]([^/\\]+)$') or path
    local base  = fname:gsub('%.[^%.]+$', '')
    local notes, numbers = extract_candidates(base)
    table.insert(entries, {
      path    = path,
      fname   = fname,
      base    = base,
      notes   = notes,
      numbers = numbers,
    })
  end

  local max_note_occ = 0
  for _, e in ipairs(entries) do
    if #e.notes > max_note_occ then max_note_occ = #e.notes end
  end

  local note_rank = nil

  for rank = 1, max_note_occ do
    local midi_values = {}
    local all_have = true
    for _, e in ipairs(entries) do
      if e.notes[rank] then
        midi_values[e.notes[rank].midi] = true
      else
        all_have = false
      end
    end
    local n_unique = 0
    for _ in pairs(midi_values) do n_unique = n_unique + 1 end
    if all_have and n_unique > 1 then
      note_rank = rank
      break
    end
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
      if n_unique > best_unique then
        best_unique = n_unique
        note_rank = rank
      end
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
      local vals = {}
      local all_have = true
      for _, e in ipairs(entries) do
        local ne = e.numbers[rank]
        if ne and ne.kind == 'bare' then
          local v = ne.val
          if v >= 0 and v <= 127 then vals[v] = true
          else all_have = false end
        else
          all_have = false
        end
      end
      local n_unique = 0
      for _ in pairs(vals) do n_unique = n_unique + 1 end
      if all_have and n_unique > 1 then
        for _, e in ipairs(entries) do
          local ne = e.numbers[rank]
          if ne and ne.kind == 'bare' then
            local pseudo = { str=ne.str, midi=ne.val, s=ne.s, e=ne.e }
            e.notes[1] = pseudo
          end
        end
        note_rank = 1
        break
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
      local midi_values = {}
      local all_have = true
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
      local vals = {}
      local all_have = true
      for _, e in ipairs(entries) do
        local ne = e.numbers[rank]
        if ne and ne.kind == 'bare' and ne.val >= 0 and ne.val <= 127 then
          vals[ne.val] = true
        else
          all_have = false
        end
      end
      local n_unique = 0
      for _ in pairs(vals) do n_unique = n_unique + 1 end
      if all_have and n_unique == 1 then
        for _, e in ipairs(entries) do
          local ne = e.numbers[rank]
          e.notes[1] = { str = ne.str, midi = ne.val, s = ne.s, e = ne.e }
        end
        note_rank = 1
        break
      end
    end
  end

  -- Last resort: no note information anywhere in the filenames. Ask for a
  -- root note instead of failing outright — a single instrument with only
  -- velocity/round-robin tags and no note token is still a legitimate case
  -- (one sample mapped across the whole keyboard).
  if not note_rank then
    local ret, input = reaper.GetUserInputs('Multisamples → RS5k', 1,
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

  if #results == 0 then
    return nil, 'No file recognized after detection.'
  end

  table.sort(results, function(a,b)
    if a.note ~= b.note then return a.note < b.note end
    if (a.vel or 0) ~= (b.vel or 0) then return (a.vel or 0) < (b.vel or 0) end
    return (a.rr or 0) < (b.rr or 0)
  end)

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
    table.sort(spans, function(a,b) return a.s > b.s end)

    local annotated = base
    for _, sp in ipairs(spans) do
      annotated = annotated:sub(1, sp.s-1)
                  .. '[' .. sp.label .. ':' .. annotated:sub(sp.s, sp.e) .. ']'
                  .. annotated:sub(sp.e+1)
    end
    return annotated
  end

  local example_entry = entries[1]
  local annotated_example = annotate(example_entry)
  local note_example = example_entry.notes[note_rank]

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
  report = report .. 'Example: ' .. example_entry.base .. '\n'
  report = report .. '       → ' .. annotated_example .. '\n\n'
  report = report .. string.format('  Note: "%s"\n', note_example and note_example.str or '?')
  if unique_note_count == 1 then
    report = report .. '  → Single note: instance(s) mapped across the whole keyboard [0-127]\n'
  end
  report = report .. '  Velocity: ' .. (any_vel and 'detected (v/vel/l tokens)' or 'not detected, full range [0-127]') .. '\n'
  report = report .. '  Round-robin: ' .. (any_rr and 'detected (rr tokens)' or 'not detected') .. '\n'
  if #failed > 0 then
    report = report .. string.format('  Skipped : %d file(s)\n', #failed)
  end
  report = report .. string.format('\nPreview (first %d of %d):\n',
    math.min(5, #results), #results)
  for i = 1, math.min(5, #results) do
    local s = results[i]
    local fname = s.path:match('[/\\]([^/\\]+)$') or s.path
    report = report .. string.format('  %-35s  note=%-3d  vel=%-4s  rr=%s\n',
      fname, s.note, s.vel and tostring(s.vel) or 'any', s.rr and tostring(s.rr) or '-')
  end

  return results, report
end

-- ---------------------------------------------------------------------------
-- Velocity mode detection
-- vel_vals: sorted list of distinct velocity values for one note
-- ---------------------------------------------------------------------------

-- Returns true if vel_vals = {1, 2, ..., N} — layer index naming
local function is_layer_mode(vel_vals)
  for i, v in ipairs(vel_vals) do
    if v ~= i then return false end
  end
  return true
end

-- Returns true if vel_vals are evenly spaced (consistent with RS5k equal split)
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

-- ---------------------------------------------------------------------------
-- Zones by midpoint split (notes) or value-as-upper-bound (velocity unbalanced)
-- ---------------------------------------------------------------------------
local function vel_zones_from_values(sorted_vels)
  local z = {}
  for i, v in ipairs(sorted_vels) do
    z[v] = { lo = (i == 1) and 0 or (sorted_vels[i-1] + 1), hi = v }
  end
  return z
end

local function zones_for(sorted_vals, lo_floor, hi_ceil)
  local z = {}
  local n = #sorted_vals
  for i, v in ipairs(sorted_vals) do
    local lo = (i==1) and lo_floor or math.ceil((sorted_vals[i-1]+v)/2)
    local hi = (i==n) and hi_ceil  or (math.ceil((v+sorted_vals[i+1])/2) - 1)
    z[v] = { lo=lo, hi=hi }
  end
  return z
end

-- Equal-width bands over [0,127] for N distinct values, in ascending order.
-- Mirrors RS5k's own FILE-list auto-split (see CLAUDE.md "Reading a FILE
-- list on export") — used when round-robin forces explicit per-instance
-- velocity zones instead of a FILE list.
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
    vel_zones = {}
    for note, vset in pairs(vel_sets) do
      local vels = {}
      for v in pairs(vset) do table.insert(vels, v) end
      table.sort(vels)
      vel_zones[note] = vel_zones_from_values(vels)
    end
  end
  return note_zones, vel_zones
end

-- ---------------------------------------------------------------------------
-- Create a single RS5k instance for one sample. If rr_index/rr_count are
-- given, also configure it as one link of a round-robin probability chain
-- (1/N, 1/(N-1)… 1), round-robin mode on, filter played notes on.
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

  reaper.TrackFX_SetParamNormalized(track, fx,  2, 0.5)  -- 0 dB, no velocity-gain sensitivity
  reaper.TrackFX_SetParamNormalized(track, fx,  3, lokey / 127)
  reaper.TrackFX_SetParamNormalized(track, fx,  4, hikey / 127)
  reaper.TrackFX_SetParamNormalized(track, fx,  5, pitch_norm(lokey))
  reaper.TrackFX_SetParamNormalized(track, fx,  6, pitch_norm(hikey))
  reaper.TrackFX_SetParamNormalized(track, fx,  9, 0)
  reaper.TrackFX_SetParamNormalized(track, fx, 11, 1)
  reaper.TrackFX_SetParamNormalized(track, fx, 12, 0)  -- loop off (no filename convention for loop points)
  reaper.TrackFX_SetParamNormalized(track, fx, 17, lovel / 127)
  reaper.TrackFX_SetParamNormalized(track, fx, 18, hivel / 127)
  if rr_index and rr_count and rr_count > 1 then
    reaper.TrackFX_SetParamNormalized(track, fx, 19, 1 / (rr_count - rr_index + 1))
    reaper.TrackFX_SetParamNormalized(track, fx, 20, 1)
    reaper.TrackFX_SetParamNormalized(track, fx, 21, 1)
  end
  reaper.TrackFX_SetOpen(track, fx, false)
end

-- ---------------------------------------------------------------------------
-- Create one RS5k instance with multiple samples as a FILE list.
-- RS5k automatically distributes them across velocity (0-127). Cannot
-- express round-robin — only used when no rr token is present in the group.
-- ---------------------------------------------------------------------------
local function add_rs5k_filelist(track, paths, lokey, hikey, pitch_keycenter)
  local fx = reaper.TrackFX_AddByName(track, 'ReaSamplOmatic5000 (Cockos)', false, -1)
  if fx < 0 then return end

  for i, path in ipairs(paths) do
    reaper.TrackFX_SetNamedConfigParm(track, fx, 'FILE' .. (i - 1), path)
  end
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'DONE', '')
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'MODE', 2)

  -- Name: strip velocity suffix from first filename
  local fname = (paths[1]:match('[/\\]([^/\\]+)$') or paths[1]):gsub('%.[^%.]+$', '')
  fname = fname:gsub('[_%-]?[VvLl]e?l?%d+', ''):gsub('[_%-]+$', '')
  reaper.TrackFX_SetNamedConfigParm(track, fx, 'renamed_name', fname)

  local function pitch_norm(note)
    local semi = math.max(-80, math.min(80, note - pitch_keycenter))
    return (semi + 80) / 160
  end

  reaper.TrackFX_SetParamNormalized(track, fx,  2, 0.5)  -- 0 dB, no velocity-gain sensitivity
  reaper.TrackFX_SetParamNormalized(track, fx,  3, lokey / 127)
  reaper.TrackFX_SetParamNormalized(track, fx,  4, hikey / 127)
  reaper.TrackFX_SetParamNormalized(track, fx,  5, pitch_norm(lokey))
  reaper.TrackFX_SetParamNormalized(track, fx,  6, pitch_norm(hikey))
  reaper.TrackFX_SetParamNormalized(track, fx,  9, 0)
  reaper.TrackFX_SetParamNormalized(track, fx, 11, 1)
  reaper.TrackFX_SetParamNormalized(track, fx, 12, 0)  -- loop off (no filename convention for loop points)
  reaper.TrackFX_SetParamNormalized(track, fx, 17, 0)    -- full velocity range
  reaper.TrackFX_SetParamNormalized(track, fx, 18, 1)
  reaper.TrackFX_SetOpen(track, fx, false)
end

-- ---------------------------------------------------------------------------
-- Build the RS5k instance(s) for one note zone, given that note's samples
-- ({ path, vel, rr }) and the global velocity mode ('none'|'layer'|'balanced'
-- |'unbalanced') detected across the whole batch.
-- ---------------------------------------------------------------------------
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
      local vals = {}
      local seen = {}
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

  -- Round-robin present at this note: FILE list can't express it, so build
  -- explicit velocity zones (or a single 0-127 zone if no vel at all) and
  -- create one instance per file, chaining round-robin within each zone.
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
-- Folder scan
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
-- Main
-- ---------------------------------------------------------------------------
local function main()
  local track = reaper.GetSelectedTrack(0, 0)
  if not track then
    reaper.MB('Select a track first.', 'Multisamples → RS5k', 0)
    return
  end

  -- 1. Get files
  local files, me_err = get_media_explorer_files()
  if not files then
    local ret, folder_input = ask_folder('Multisamples → RS5k', 'Sample folder path')
    if not ret or folder_input == '' then return end
    folder_input = folder_input:match('^%s*(.-)%s*$'):gsub('[/\\]$','')
    reaper.SetExtState('rs5k_automap', 'last_folder', folder_input, true)
    files = scan_folder(folder_input)
    if #files == 0 then
      reaper.MB('No audio files found in:\n' .. folder_input, 'Multisamples → RS5k', 0)
      return
    end
  end

  -- 2. Auto-detect
  local samples, report = auto_detect(files)
  if not samples then
    reaper.MB('Detection failed:\n\n' .. report, 'Multisamples → RS5k', 0)
    return
  end

  -- 3. Determine global velocity mode (layer / balanced / unbalanced / none)
  local vel_mode = 'none'
  local vel_by_note = {}
  for _, s in ipairs(samples) do
    if s.vel then
      if not vel_by_note[s.note] then vel_by_note[s.note] = {} end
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
    if is_layer_mode(ref_vels) then
      vel_mode = 'layer'
    elseif is_balanced(ref_vels) then
      vel_mode = 'balanced'
    else
      vel_mode = 'unbalanced'
    end
  end

  if vel_mode ~= 'none' then
    local desc = {
      layer      = 'layer indices (vel1, vel2…) → FILE list per zone',
      balanced   = 'balanced values → FILE list per zone',
      unbalanced = 'custom ranges → separate RS5k per layer',
    }
    report = report .. '  Velocity mode: ' .. (desc[vel_mode] or vel_mode) .. '\n'
  end

  -- 4. Confirm
  local confirmed = reaper.MB(report .. '\nProceed?', 'Multisamples → RS5k', 4)
  if confirmed ~= 6 then return end

  -- 5. Build note zones + create RS5k instances
  local note_zones = build_zones(samples)

  reaper.Undo_BeginBlock()
  clear_rs5k_instances(track)

  local by_note, unique_notes, seen_notes = {}, {}, {}
  for _, s in ipairs(samples) do
    if not seen_notes[s.note] then
      seen_notes[s.note] = true
      table.insert(unique_notes, s.note)
    end
    by_note[s.note] = by_note[s.note] or {}
    table.insert(by_note[s.note], s)
  end
  table.sort(unique_notes)

  local count = 0
  for _, note in ipairs(unique_notes) do
    local nz = note_zones[note]
    if nz then
      build_note_instances(track, note, by_note[note], nz.lo, nz.hi, vel_mode)
      count = count + #by_note[note]
    end
  end

  reaper.Undo_EndBlock('Multisamples → RS5k', -1)
  reaper.UpdateArrange()

  reaper.MB(count .. ' sample(s) mapped.', 'Multisamples → RS5k', 0)
end

main()
