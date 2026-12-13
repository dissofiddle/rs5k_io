-- @description Export selected items to one RS5k instance as velocity layers
-- @author dissofiddle
-- @version 0.1
-- @about
--   Glues each selected audio item independently, then loads all resulting
--   files as a FILE list in a single RS5k instance on the selected track.
--   RS5k automatically distributes files across the full velocity range (0-127).
--   Items are sorted by timeline position — arrange them soft to loud beforehand.
--   Items are removed from the timeline after export (use Undo to revert).

for key in pairs(reaper) do _G[key] = reaper[key] end

-- ---------------------------------------------------------------------------
-- Collect and sort selected audio items by timeline position
-- ---------------------------------------------------------------------------
local function collect_items()
  local items = {}
  for i = 0, reaper.CountSelectedMediaItems(0) - 1 do
    local item = reaper.GetSelectedMediaItem(0, i)
    local take = reaper.GetActiveTake(item)
    if take and not reaper.TakeIsMIDI(take) then
      table.insert(items, item)
    end
  end
  table.sort(items, function(a, b)
    return reaper.GetMediaItemInfo_Value(a, 'D_POSITION')
         < reaper.GetMediaItemInfo_Value(b, 'D_POSITION')
  end)
  return items
end

-- ---------------------------------------------------------------------------
-- Glue each item in the list independently and return the resulting file paths.
-- After gluing, REAPER replaces the original item with a new rendered item
-- and leaves it selected — we grab its source path immediately.
-- ---------------------------------------------------------------------------
local function glue_and_collect(items)
  local file_paths = {}
  local new_item_guids = {}

  for _, item in ipairs(items) do
    reaper.Main_OnCommand(40289, 0)      -- deselect all items
    reaper.SetMediaItemSelected(item, true)
    reaper.Main_OnCommand(40362, 0)      -- Item: Glue items (renders to new file)

    local new_item = reaper.GetSelectedMediaItem(0, 0)
    if new_item then
      local take = reaper.GetActiveTake(new_item)
      if take and not reaper.TakeIsMIDI(take) then
        local src  = reaper.GetMediaItemTake_Source(take)
        local path = reaper.GetMediaSourceFileName(src, '')
        if path and path ~= '' then
          table.insert(file_paths, path)
          local _, guid = reaper.GetSetMediaItemInfo_String(new_item, 'GUID', '', false)
          table.insert(new_item_guids, guid)
        end
      end
    end
  end

  return file_paths, new_item_guids
end

-- ---------------------------------------------------------------------------
-- Remove items by GUID (they may have shifted indices after gluing)
-- ---------------------------------------------------------------------------
local function remove_items_by_guid(guids)
  local guid_set = {}
  for _, g in ipairs(guids) do guid_set[g] = true end

  reaper.Main_OnCommand(40289, 0) -- deselect all
  for i = 0, reaper.CountMediaItems(0) - 1 do
    local item = reaper.GetMediaItem(0, i)
    local _, guid = reaper.GetSetMediaItemInfo_String(item, 'GUID', '', false)
    if guid_set[guid] then
      reaper.SetMediaItemSelected(item, true)
    end
  end
  reaper.Main_OnCommand(40006, 0) -- Item: Remove items
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
local function main()
  local dest_track = reaper.GetSelectedTrack(0, 0)
  if not dest_track then
    reaper.MB('Please select a destination track first.', 'Items → RS5k velocity layers', 0)
    return
  end

  local items = collect_items()
  if #items == 0 then
    reaper.MB('No audio items selected.', 'Items → RS5k velocity layers', 0)
    return
  end

  local ret, input = reaper.GetUserInputs(
    'Items → RS5k velocity layers', 1,
    string.format('MIDI note (0-127)  [%d item(s) selected]:', #items),
    '60')
  if not ret then return end
  local midi_note = math.max(0, math.min(127, math.floor(tonumber(input) or 60)))

  reaper.Undo_BeginBlock()

  local file_paths, new_guids = glue_and_collect(items)

  if #file_paths == 0 then
    reaper.MB('No files could be exported from the selected items.', 'Items → RS5k velocity layers', 0)
    reaper.Undo_EndBlock('Items → RS5k velocity layers', -1)
    return
  end

  -- Create one RS5k instance on the destination track
  local fx = reaper.TrackFX_AddByName(dest_track, 'ReaSamplOmatic5000 (Cockos)', false, -1)
  if fx < 0 then
    reaper.MB('Could not add RS5k to track.', 'Items → RS5k velocity layers', 0)
    reaper.Undo_EndBlock('Items → RS5k velocity layers', -1)
    return
  end

  for i, path in ipairs(file_paths) do
    reaper.TrackFX_SetNamedConfigParm(dest_track, fx, 'FILE' .. (i - 1), path)
  end
  reaper.TrackFX_SetNamedConfigParm(dest_track, fx, 'DONE', '')
  reaper.TrackFX_SetNamedConfigParm(dest_track, fx, 'MODE', 2)

  local note_norm = midi_note / 127
  reaper.TrackFX_SetParamNormalized(dest_track, fx,  2, 0.5)       -- 0 dB, no vel-gain sensitivity
  reaper.TrackFX_SetParamNormalized(dest_track, fx,  3, note_norm)  -- lokey
  reaper.TrackFX_SetParamNormalized(dest_track, fx,  4, note_norm)  -- hikey
  reaper.TrackFX_SetParamNormalized(dest_track, fx,  5, 0.5)        -- no pitch shift at lokey
  reaper.TrackFX_SetParamNormalized(dest_track, fx,  6, 0.5)        -- no pitch shift at hikey
  reaper.TrackFX_SetParamNormalized(dest_track, fx,  9, 0)          -- attack 0
  reaper.TrackFX_SetParamNormalized(dest_track, fx, 11, 1)          -- obey note-offs
  reaper.TrackFX_SetParamNormalized(dest_track, fx, 17, 0)          -- lovel = 0
  reaper.TrackFX_SetParamNormalized(dest_track, fx, 18, 1)          -- hivel = 127
  reaper.TrackFX_SetOpen(dest_track, fx, false)

  -- Remove glued items from timeline (data is now in RS5k)
  remove_items_by_guid(new_guids)

  reaper.Undo_EndBlock('Items → RS5k velocity layers', -1)
  reaper.UpdateArrange()

  local msg = string.format('%d sample(s) loaded as velocity layers on note %d.', #file_paths, midi_note)
  if #file_paths < #items then
    msg = msg .. string.format('\n(%d item(s) could not be exported.)', #items - #file_paths)
  end
  reaper.MB(msg, 'Items → RS5k velocity layers', 0)
end

main()
