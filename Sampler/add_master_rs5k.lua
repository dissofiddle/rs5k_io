-- @description Add a master RS5k instance to control ADSR of all RS5k on selected track
-- @author dissofiddle
-- @version 0.4
-- @about
--   Adds a "ghost" RS5k instance (no sample) to the selected track and links
--   the ADSR parameters of all existing instances to this master via REAPER's
--   PROGRAMENV/PLINK system. Editing attack/decay/sustain/release on the master
--   updates all slave instances.
--
--   The master is initialized with the parameter values of the first slave,
--   so adding it doesn't reset the current sound.
--
--   On launch it asks whether to also link sample start, sample end and loop
--   start. Answer No (keep per-sample trims) when the samples were trimmed
--   one by one, e.g. after an SFZ import with offset/end/loop_start: linking
--   makes every sample take the first sample's values. Start and end are
--   fractions of each file's length, so samples of different lengths are
--   cut at different times.

for key in pairs(reaper) do _G[key] = reaper[key] end

-- Parameters to link from master to slaves.
-- Note range (3,4), pitch zone (5,6), sample (FILE), vel range (17,18)
-- remain independent per instance.
local PARAMS_TO_LINK = {
  0,   -- volume
  1,   -- pan
  2,   -- gain for minimum velocity
  7,   -- MIDI channel (intentional here — handle with care)
  9,   -- attack
  10,  -- release
  11,  -- obey note-offs
  12,  -- loop
  15,  -- pitch adjust
  16,  -- pitchbend range
  22,  -- crossfade loop length
  24,  -- decay
  25,  -- sustain
  26,  -- release (note-off)
  27,  -- use note-off release override
  29,  -- portamento
}

-- Linked only if the user says so (see @about): these overwrite per-sample
-- trims with the first sample's values.
local OPTIONAL_LINKS = {
  13,  -- sample start offset
  14,  -- sample end offset
  23,  -- loop start offset
}


-- RS5k parameter reference (from debug_rs5k_params.lua):
--  param  0 : Volume                          norm=0.5000  fmt="+0.0"
--  param  1 : Pan                             norm=0.5000  fmt="0.50"
--  param  2 : Gain for minimum velocity       norm=0.5000  fmt="+0.0"
--  param  3 : Note range start                norm=0.0000  fmt="0"
--  param  4 : Note range end                  norm=0.1969  fmt="25"
--  param  5 : Pitch for start note            norm=0.3500  fmt="-24"
--  param  6 : Pitch for end note              norm=0.5063  fmt="1"
--  param  7 : MIDI channel                    norm=0.0000  fmt="0"
--  param  8 : Max voices                      norm=0.1111  fmt="8"
--  param  9 : Attack                          norm=0.0005  fmt="1.00"
--  param 10 : Release                         norm=0.0005  fmt="1"
--  param 11 : Obey note-offs                  norm=0.0000  fmt="0"
--  param 12 : Loop (requires note-offs)       norm=1.0000  fmt="1"
--  param 13 : Sample start offset             norm=0.0000  fmt="0.000"
--  param 14 : Sample end offset               norm=1.0000  fmt="1.000"
--  param 15 : Pitch adjust                    norm=0.5000  fmt="0.00"
--  param 16 : Pitchbend range                 norm=0.1667  fmt="2.0"
--  param 17 : Minimum velocity                norm=0.0000  fmt="0"
--  param 18 : Maximum velocity                norm=1.0000  fmt="127"
--  param 19 : Probability of hitting          norm=1.0000  fmt="100"
--  param 20 : Round-robin mode                norm=0.0000  fmt="0"
--  param 21 : Filter played notes             norm=0.0000  fmt="0"
--  param 22 : Crossfade loop length           norm=0.0000  fmt="0.00"
--  param 23 : Loop start offset               norm=0.0000  fmt="0.00"
--  param 24 : Decay                           norm=0.0160  fmt="250"
--  param 25 : Sustain                         norm=0.5000  fmt="+0.0"
--  param 26 : Release (note-off)              norm=0.0003  fmt="1"
--  param 27 : Use note-off release override   norm=0.0000  fmt="0"
--  param 28 : Legacy voice re-use mode        norm=0.0000  fmt="0"
--  param 29 : Portamento                      norm=0.0000  fmt="0"
--  param 30 : Bypass                          norm=0.0000  fmt="normal"


-- ---------------------------------------------------------------------------
-- Build a PROGRAMENV block linking param_idx of the slave to the same param
-- on the master.
-- offset = master position relative to slave in the chain
--          (positive if master is after slave)
-- ---------------------------------------------------------------------------
local function make_programenv(param_idx, offset)
  return string.format(
    '<PROGRAMENV %d:%d 0\nPARAMBASE 0\nLFO 0\nLFOWT 1 1\nAUDIOCTL 0\nAUDIOCTLWT 1 1\nPLINK 1 0:%d %d:%d 0\nMODWND 0 232 146 580 423\n>',
    param_idx, param_idx,
    offset,
    param_idx, param_idx
  )
end

-- ---------------------------------------------------------------------------
-- Inject PROGRAMENV blocks into the track state chunk.
-- master_chain_pos: 0-based index of the master in the FX chain.
-- ---------------------------------------------------------------------------
local function inject_links(chunk, master_chain_pos)
  local lines = {}
  for line in (chunk .. '\n'):gmatch('([^\n]*)\n') do
    table.insert(lines, line)
  end

  local in_fxchain    = false
  local in_rs5k       = false
  local chain_pos     = -1
  local wak_entries   = {}

  for i, line in ipairs(lines) do
    if line:match('^<FXCHAIN') then
      in_fxchain = true
      chain_pos  = -1
    end
    if not in_fxchain then goto continue end

    if line:match('^BYPASS ') then
      chain_pos = chain_pos + 1
      in_rs5k   = false
    end

    if line:find('ReaSamplOmatic5000', 1, true) then
      in_rs5k = true
    end

    if in_rs5k and line:match('^WAK ') then
      table.insert(wak_entries, { line_idx = i, chain_pos = chain_pos })
      in_rs5k = false
    end

    ::continue::
  end

  for i = #wak_entries, 1, -1 do
    local entry = wak_entries[i]
    if entry.chain_pos ~= master_chain_pos then
      local offset = master_chain_pos - entry.chain_pos

      local env_lines = {}
      for _, param in ipairs(PARAMS_TO_LINK) do
        local block = make_programenv(param, offset)
        for l in (block .. '\n'):gmatch('([^\n]*)\n') do
          table.insert(env_lines, l)
        end
      end
      while env_lines[#env_lines] == '' do table.remove(env_lines) end

      for j = #env_lines, 1, -1 do
        table.insert(lines, entry.line_idx, env_lines[j])
      end
    end
  end

  return table.concat(lines, '\n')
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
local function main()
  local track = reaper.GetSelectedTrack(0, 0)
  if not track then
    reaper.MB('Select a track with RS5k instances.', 'Master RS5k', 0)
    return
  end

  -- Find existing RS5k instances; record position of first slave.
  -- A track that already has a master is left alone: adding a second one
  -- would stack a second set of links on every slave.
  local first_slave = nil
  local rs5k_count  = 0
  for i = 0, reaper.TrackFX_GetCount(track) - 1 do
    local _, p3 = reaper.TrackFX_GetParamName(track, i, 3, '')
    local _, p4 = reaper.TrackFX_GetParamName(track, i, 4, '')
    if p3 and p4 and p3:find('range') and p4:find('range') then
      local _, name = reaper.TrackFX_GetNamedConfigParm(track, i, 'renamed_name')
      if name == 'MASTER' then
        reaper.MB('This track already has a MASTER RS5k instance.\n' ..
          'Delete it first to create a new one.', 'Master RS5k', 0)
        return
      end
      if not first_slave then first_slave = i end
      rs5k_count = rs5k_count + 1
    end
  end

  if rs5k_count == 0 then
    reaper.MB('No RS5k instance found on the selected track.', 'Master RS5k', 0)
    return
  end

  local ans = reaper.MB(
    'Also link sample start, sample end and loop start to the master?\n\n' ..
    'Yes: every sample takes the first sample\'s start, end and loop start.\n' ..
    'No: keep each sample\'s own trims (recommended after an SFZ import).',
    'Master RS5k', 3)
  if ans == 2 then return end -- Cancel
  if ans == 6 then
    for _, param in ipairs(OPTIONAL_LINKS) do PARAMS_TO_LINK[#PARAMS_TO_LINK + 1] = param end
  end

  -- Read PARAMS_TO_LINK values from the first slave so master can start there
  local slave_params = {}
  if first_slave then
    for _, param in ipairs(PARAMS_TO_LINK) do
      slave_params[param] = reaper.TrackFX_GetParamNormalized(track, first_slave, param)
    end
  end

  reaper.Undo_BeginBlock()

  -- Add master RS5k at end of chain
  local master_idx       = reaper.TrackFX_AddByName(track, 'ReaSamplOmatic5000 (Cockos)', false, -1)
  local master_chain_pos = reaper.TrackFX_GetCount(track) - 1

  -- Initialize master with first slave's param values (preserves current sound)
  for param, val in pairs(slave_params) do
    reaper.TrackFX_SetParamNormalized(track, master_idx, param, val)
  end

  -- Configure master: no sample, display name
  reaper.TrackFX_SetNamedConfigParm(track, master_idx, 'renamed_name', 'MASTER')
  reaper.TrackFX_SetNamedConfigParm(track, master_idx, 'MODE', 2)
  reaper.TrackFX_SetOpen(track, master_idx, false)

  -- Read chunk, inject links, write back
  local _, chunk = reaper.GetTrackStateChunk(track, '', false)
  local new_chunk = inject_links(chunk, master_chain_pos)

  if not reaper.SetTrackStateChunk(track, new_chunk, false) then
    reaper.MB('Error: could not write modified chunk.', 'Master RS5k', 0)
  end

  reaper.Undo_EndBlock('Add Master RS5k', -1)
  reaper.UpdateArrange()
end

main()
