-- lib/sequencer.lua — schicksalslied 2.0 per-cell sequins + clock-loop state
-- Owns: Seq[x][y], Toggled[x][y], Momentary[x][y], clock_ids[x][y]
-- Owns: seq_mode and value_mode runtime calculations per cell
-- Loaded once by schicksalslied.lua's init().
--
-- Cell ID convention:
--   - Lua-internal cell key: composite "<col>_<row>" string (e.g., "3_2" for col 3, row 2)
--   - SC-side cellId: same string symbol (\3_2 etc.)
--   - Cells exist for rows 2, 4, 6, 8 (toggle rows); state for rows 1/3/5/7 is just
--     Momentary[x][y] for LED feedback during press.

local Sequins = require 'sequins'
local Timing  = include_once 'lib/timing'
local Sequencer = {}

-- ========================================================================
-- STATE TABLES
-- ========================================================================

-- Per-cell sequins (raw ASCII byte values). Indexed Seq[x][y].
Sequencer.Seq = {}

-- Per-cell toggle state (sequencer-enabled). Indexed Toggled[x][y].
Sequencer.Toggled = {}

-- Per-cell momentary state (grid key held down). For LED brightness.
Sequencer.Momentary = {}

-- Per-cell clock loop ID (returned by clock.run). Indexed Clock_Ids[x][y].
Sequencer.Clock_Ids = {}

-- Per-cell "fire pulse" decay counter (for currently-firing LED flash visual).
-- Currently unused in Phase 2 — populated/decayed in Phase 5's grid_redraw.
Sequencer.Fire_Decay = {}

-- Global pause flag. K2 toggles this; pause is clock-quantized via pause_pending.
Sequencer.Paused = false
Sequencer.Pause_Pending = false
Sequencer.Unpause_Pending = false

-- ========================================================================
-- INITIALIZATION
-- ========================================================================

-- Build empty state tables for all grid cells.
-- Toggle rows (sequencer-enabled): 2, 4, 6, 8
-- Momentary-only rows: 1, 3, 5, 7
-- All rows 1-8 cols 1-16 get Momentary state for LED feedback.
function Sequencer.init()
    for x = 1, 16 do
        Sequencer.Seq[x] = {}
        Sequencer.Toggled[x] = {}
        Sequencer.Momentary[x] = {}
        Sequencer.Clock_Ids[x] = {}
        Sequencer.Fire_Decay[x] = {}
        for y = 1, 8 do
            Sequencer.Seq[x][y] = Sequins({ string.byte(" ") })
            Sequencer.Toggled[x][y] = false
            Sequencer.Momentary[x][y] = false
            Sequencer.Clock_Ids[x][y] = nil
            Sequencer.Fire_Decay[x][y] = 0
        end
    end
    Sequencer._init_seq_modes()
    Sequencer._init_value_modes()
end

-- ========================================================================
-- ASCII / SEQUINS HELPERS
-- ========================================================================

-- Convert a Lua string to a table of ASCII byte values.
-- Empty string returns { string.byte(' ') } as a safe placeholder.
function Sequencer.string_to_bytes(s)
    if s == nil or #s == 0 then
        return { string.byte(" ") }
    end
    local t = {}
    for i = 1, #s do
        table.insert(t, string.byte(s, i))
    end
    return t
end

-- Gridless-friendly string assignment surface.
-- history is the text-line list owned by schicksalslied.lua, shared so the
-- per-cell `cell_X_Y_string` param can list slots and so post-assignment
-- sync can map a cell's content back to a slot index.
Sequencer.history = {}

-- Per-cell record of the string most recently assigned, keyed by "x_y".
-- Tracks the original string (not the byte sequence) so we can re-resolve
-- which slot the cell points to whenever history changes.
Sequencer._cell_assigned_strings = {}

-- Refresh hook wired by schicksalslied.lua's init. Called whenever history
-- mutates so cell string params can rebuild their option lists.
Sequencer.on_history_changed_fn = nil

function Sequencer.add_history(str)
    if str == nil or #str == 0 then return end
    table.insert(Sequencer.history, str)
    if Sequencer.on_history_changed_fn then Sequencer.on_history_changed_fn() end
end

function Sequencer.remove_last_history()
    if #Sequencer.history > 0 then
        table.remove(Sequencer.history, #Sequencer.history)
        if Sequencer.on_history_changed_fn then Sequencer.on_history_changed_fn() end
    end
end

-- Hook for params-side reaction when a cell's string is (re-)assigned.
-- voice_params installs this so the cell's string param can re-sync.
Sequencer.on_cell_assigned_fn = nil

-- Assign a new byte sequence to the cell's Sequins instance.
-- Used by odd-row grid presses (rows 3, 5, 7) which target the cell ABOVE
-- in the corresponding even row (y - 1), and by the `cell_X_Y_string`
-- param's action. `silent=true` skips the params-side sync hook so the
-- param's own action can call this without re-firing itself.
function Sequencer.assign(x, y, str, silent)
    if Sequencer.Seq[x] and Sequencer.Seq[x][y] then
        Sequencer.Seq[x][y]:settable(Sequencer.string_to_bytes(str))
    end
    Sequencer._cell_assigned_strings[x .. '_' .. y] = str
    if not silent and Sequencer.on_cell_assigned_fn then
        Sequencer.on_cell_assigned_fn(x, y)
    end
end

-- Read the next byte from a cell's sequins. Returns the raw byte value.
-- Called by cell_roles.dispatch for the cell's role-specific mapping.
function Sequencer.next_byte(x, y)
    if Sequencer.Seq[x] and Sequencer.Seq[x][y] then
        return Sequencer.Seq[x][y]()
    end
    return string.byte(" ")
end

-- ========================================================================
-- CLOCK LOOPS (per toggle cell)
-- ========================================================================

-- Forward reference: set by schicksalslied.lua's init() to cell_roles.dispatch.
-- Decoupled from cell_roles here so sequencer doesn't require cell_roles at load time.
Sequencer.dispatch_fn = nil

-- Returns a coroutine body for cell [x][y]. Runs forever; gates on Toggled + Paused.
--
-- Two clock-sync strategies, chosen per-tick by current seq_mode:
--
--   modes 1 (lied/sequins) + 2 (fixed): absolute beat-grid sync. Fires land on
--   the rate's natural multiples relative to clock zero. Preserves naherinlied
--   semantics and makes the per-cell seq_phase param meaningful (backbeat).
--
--   modes 3 (user_seq) + 4 (random): relative sync. Each fire is exactly the
--   computed rate (in beats) from the previous fire. Fixes the [1, 2] pattern
--   bug where absolute sync would collapse onto every integer beat — because
--   sync(2) from beat 1 lands on beat 2, not beat 3. The trick is to pass
--   offset = current_beat % rate so the alignment "moves with us."
local function step_for(x, y)
    local phase_id = 'cell_' .. x .. '_' .. y .. '_seq_phase'
    local mode_id  = 'cell_' .. x .. '_' .. y .. '_seq_mode'
    return function()
        while true do
            local rate = Sequencer.get_rate(x, y)
            local mode_idx = params.lookup[mode_id] and params:get(mode_id) or 1
            if mode_idx == 3 or mode_idx == 4 then
                local now = clock.get_beats()
                clock.sync(rate, now % rate)
            else
                local phase = params.lookup[phase_id] and params:get(phase_id) or 0
                if phase > 0 then
                    clock.sync(rate, phase)
                else
                    clock.sync(rate)
                end
            end
            if Sequencer.Toggled[x][y] and (not Sequencer.Paused) then
                if Sequencer.dispatch_fn then
                    Sequencer.dispatch_fn(x, y)
                end
                -- Bump fire decay for LED flash visual (consumed by grid_redraw)
                Sequencer.Fire_Decay[x][y] = 4
            end
        end
    end
end

-- Start one clock loop per toggle cell (rows 2, 4, 6, 8 × 16 cols = 64 loops).
-- Note: row 8 cols 13-16 are NOT sequencer triggers (they're the granular
-- freeze / mic / granular-out / mic-monitor toggles); their clock loops still
-- run but do nothing on tick. See cell_roles.lua's row-8 handling.
function Sequencer.start_all_clocks()
    for x = 1, 16 do
        for y = 2, 8, 2 do  -- rows 2, 4, 6, 8
            Sequencer.Clock_Ids[x][y] = clock.run(step_for(x, y))
        end
    end
end

-- Stop all clock loops. Called from schicksalslied.cleanup().
function Sequencer.stop_all_clocks()
    for x = 1, 16 do
        for y = 2, 8, 2 do
            if Sequencer.Clock_Ids[x][y] then
                clock.cancel(Sequencer.Clock_Ids[x][y])
                Sequencer.Clock_Ids[x][y] = nil
            end
        end
    end
end

-- ========================================================================
-- PAUSE / RESUME (K2 — clock-quantized)
-- ========================================================================

-- K2 press handler. Toggles Paused via a 1-beat-quantized pending flag.
-- Pause arrives on the next beat boundary; resume similarly delayed.
function Sequencer.toggle_pause()
    if Sequencer.Paused then
        if not Sequencer.Unpause_Pending then
            Sequencer.Unpause_Pending = true
            clock.run(function()
                clock.sync(1)
                Sequencer.Paused = false
                Sequencer.Unpause_Pending = false
                grid_dirty = true
            end)
        end
    else
        if not Sequencer.Pause_Pending then
            Sequencer.Pause_Pending = true
            clock.run(function()
                clock.sync(1)
                Sequencer.Paused = true
                Sequencer.Pause_Pending = false
                grid_dirty = true
            end)
        end
    end
end

-- ========================================================================
-- SEQ MODE — clock rate per cell per tick
-- ========================================================================
-- Four modes per spec §7:
--   sequins  : rate = Seq[x][y]() / Seq[x][y]() * scale (consumes 2 bytes)
--   fixed    : rate = fixed_value (a constant)
--   user_seq : rate cycles through a user-configured pattern of N step durations
--   random   : rate = math.random(min, max) per tick
--
-- Sub-plan C will add the full per-cell params menu wiring. For Sub-plan B,
-- we use sensible defaults that match spec §7's naherinlied-derived defaults.

-- Default seq_mode per cell. Keyed by [x][y] for toggle rows.
-- Format: { mode = 'sequins'|'fixed'|'user_seq'|'random', args... }
Sequencer.Seq_Mode = {}

-- Preset user-sequence patterns. Replicates spec §7's mention of naherinlied's
-- seqs[1..4]. cell_roles or schicksalslied.lua can swap these via params later.
Sequencer.User_Seq_Patterns = {
    Sequins({ 0.25, 0.25, 15.5 }),
    Sequins({ 0.5, 15, 0.5 }),
    Sequins({ 0.25, 15.25, 0.25, 0.25 }),
    Sequins({ 0.5, 0.5, 14.5, 0.5 }),
}

-- Default seq_mode per cell, matching naherinlied's column behavior.
local function default_seq_mode_for(x, y)
    if y == 2 then
        -- Row 2 (row-2 voice/crow cells): col-specific defaults per naherinlied
        if x == 1 or x == 2 then return { mode = 'fixed', fixed_value = 8 }
        elseif x >= 3 and x <= 8 then return { mode = 'sequins', scale = 8 }
        elseif x == 9 then return { mode = 'user_seq', pattern_index = 1 }
        elseif x == 10 then return { mode = 'user_seq', pattern_index = 2 }
        elseif x == 11 then return { mode = 'user_seq', pattern_index = 3 }
        elseif x == 12 then return { mode = 'user_seq', pattern_index = 4 }
        elseif x == 13 then return { mode = 'fixed', fixed_value = 3 }
        elseif x == 14 then return { mode = 'fixed', fixed_value = 1.5 }
        elseif x == 15 then return { mode = 'fixed', fixed_value = 1 }
        elseif x == 16 then return { mode = 'fixed', fixed_value = 0.5 }
        end
    elseif y == 4 or y == 6 then
        -- Sampler rows: fixed 2 across all cols
        return { mode = 'fixed', fixed_value = 2 }
    elseif y == 8 then
        -- One-shot row: random(1, 16)
        return { mode = 'random', random_min = 1, random_max = 16 }
    end
    return { mode = 'fixed', fixed_value = 1 }
end

-- Populate defaults — call from Sequencer.init()
function Sequencer._init_seq_modes()
    for x = 1, 16 do
        Sequencer.Seq_Mode[x] = {}
        for y = 2, 8, 2 do
            Sequencer.Seq_Mode[x][y] = default_seq_mode_for(x, y)
        end
    end
end

-- Compute the rate for cell [x][y]'s next tick based on its current seq_mode.
-- Reads live from params (Sub-plan C wired the params; until they're added,
-- falls back to the in-memory Seq_Mode table populated by _init_seq_modes).
function Sequencer.get_rate(x, y)
    local prefix = 'cell_' .. x .. '_' .. y .. '_seq_'
    local mode_param_id = prefix .. 'mode'

    -- If params haven't been added yet (early-boot / pre-Sub-plan-C),
    -- fall back to the in-memory Seq_Mode table.
    if params.lookup[mode_param_id] == nil then
        local sm = Sequencer.Seq_Mode[x] and Sequencer.Seq_Mode[x][y]
        if sm == nil then return 1 end
        if sm.mode == 'fixed' then return sm.fixed_value or 1
        elseif sm.mode == 'sequins' then
            local seq = Sequencer.Seq[x][y]
            local num = seq()
            local den = seq()
            local scale = sm.scale or 1
            if den == 0 then return scale end
            return (num / den) * scale
        elseif sm.mode == 'user_seq' then
            local pat = Sequencer.User_Seq_Patterns[sm.pattern_index or 1]
            if pat then return pat() end
            return 1
        elseif sm.mode == 'random' then
            -- random bounds may be non-integer; use float-safe form
            local lo = sm.random_min or 1
            local hi = sm.random_max or 16
            return math.random() * (hi - lo) + lo
        end
        return 1
    end

    -- Live params present — read mode and per-mode args from params.
    -- Mode option indices: 1=sequins-derived, 2=fixed, 3=user sequence, 4=random
    local mode_idx = params:get(mode_param_id)
    if mode_idx == 1 then  -- sequins-derived
        local seq = Sequencer.Seq[x][y]
        local num = seq()
        local den = seq()
        local scale = params:get(prefix .. 'scale') or 1
        if den == 0 then return scale end
        return (num / den) * scale
    elseif mode_idx == 2 then  -- fixed
        return Timing.value(params:get(prefix .. 'fixed_value')) or 1
    elseif mode_idx == 3 then  -- user_seq
        return Sequencer._user_seq_step(x, y)
    elseif mode_idx == 4 then  -- random
        -- random_min/max are option indices into Timing.OPTIONS, so picking
        -- a random index in [min, max] gives a musical-grid output without
        -- needing post-process snapping.
        local lo_idx = params:get(prefix .. 'random_min') or 1
        local hi_idx = params:get(prefix .. 'random_max') or #Timing.OPTIONS
        if lo_idx > hi_idx then lo_idx, hi_idx = hi_idx, lo_idx end
        return Timing.value(math.random(lo_idx, hi_idx))
    end
    return 1
end

-- Per-cell user-sequence step (cycles through configured steps).
-- Cursor is held in Sequencer._user_seq_cursors[x][y].
Sequencer._user_seq_cursors = {}
function Sequencer._user_seq_step(x, y)
    if Sequencer._user_seq_cursors[x] == nil then
        Sequencer._user_seq_cursors[x] = {}
    end
    local prefix = 'cell_' .. x .. '_' .. y .. '_seq_'
    local num_steps = params:get(prefix .. 'num_steps') or 4
    local cursor = (Sequencer._user_seq_cursors[x][y] or 0) % num_steps + 1
    Sequencer._user_seq_cursors[x][y] = cursor
    local idx = params:get(prefix .. 'step_' .. cursor .. '_duration')
    return Timing.value(idx) or 1
end

-- ========================================================================
-- VALUE MODE — value generation for sampler/one-shot cells
-- ========================================================================
-- Sampler trigger cells emit position + duration; sampler rate cells emit
-- rate; one-shot cells emit rate. Each value has its own value_mode config
-- with the same 4 options as seq_mode.
--
-- For Sub-plan B, all value_modes default to 'lied' (value derived from
-- cell's sequins with role-specific mapping). Sub-plan C adds per-cell
-- value_mode params.

-- Value_Mode[x][y][value_kind] = { mode, args... }
-- value_kind: 'position', 'duration', 'rate'
Sequencer.Value_Mode = {}

-- Default value_mode is always 'lied' for Sub-plan B; the mapping happens
-- in cell_roles.dispatch (Phase 3 / Task 3.2).
local function default_value_mode()
    return { mode = 'lied' }
end

function Sequencer._init_value_modes()
    for x = 1, 16 do
        Sequencer.Value_Mode[x] = {}
        for y = 4, 8, 2 do  -- rows 4, 6, 8
            Sequencer.Value_Mode[x][y] = {
                position = default_value_mode(),
                duration = default_value_mode(),
                rate     = default_value_mode(),
            }
        end
    end
end

-- Compute a value for cell [x][y]'s value_kind ('position'|'duration'|'rate').
-- Returns nil for 'lied' mode (caller derives from sequins directly).
-- With `hold`, 'user sequence' mode returns the current step without moving on.
function Sequencer.get_value(x, y, value_kind, hold)
    local prefix = 'cell_' .. x .. '_' .. y .. '_' .. value_kind .. '_'
    local mode_param_id = prefix .. 'mode'

    if params.lookup[mode_param_id] == nil then
        -- Fallback to in-memory Value_Mode (Sub-plan B's defaults)
        local vm = Sequencer.Value_Mode[x]
            and Sequencer.Value_Mode[x][y]
            and Sequencer.Value_Mode[x][y][value_kind]
        if vm == nil then return nil end
        if vm.mode == 'lied' then return nil
        elseif vm.mode == 'fixed' then return vm.fixed_value
        elseif vm.mode == 'random' then
            return math.random() * ((vm.random_max or 1) - (vm.random_min or 0))
                + (vm.random_min or 0)
        end
        return nil
    end

    -- Mode option indices: 1=lied, 2=fixed, 3=user sequence, 4=random
    -- Rate kind stores option indices into Timing.RATE_OPTIONS (musical
    -- fractions incl. negatives + 0). Position/duration store raw floats.
    local rate_mode = (value_kind == 'rate')
    local mode_idx = params:get(mode_param_id)
    if mode_idx == 1 then return nil  -- lied
    elseif mode_idx == 2 then
        local raw = params:get(prefix .. 'fixed_value')
        return rate_mode and Timing.rate_value(raw) or raw
    elseif mode_idx == 3 then return Sequencer._user_value_step(x, y, value_kind, hold)
    elseif mode_idx == 4 then
        if rate_mode then
            local lo_idx = params:get(prefix .. 'random_min') or 1
            local hi_idx = params:get(prefix .. 'random_max') or #Timing.RATE_OPTIONS
            if lo_idx > hi_idx then lo_idx, hi_idx = hi_idx, lo_idx end
            return Timing.rate_value(math.random(lo_idx, hi_idx))
        end
        local lo = params:get(prefix .. 'random_min') or 0
        local hi = params:get(prefix .. 'random_max') or 1
        return math.random() * (hi - lo) + lo
    end
    return nil
end

Sequencer._user_value_cursors = {}
function Sequencer._user_value_step(x, y, value_kind, hold)
    if Sequencer._user_value_cursors[x] == nil then
        Sequencer._user_value_cursors[x] = {}
    end
    if Sequencer._user_value_cursors[x][y] == nil then
        Sequencer._user_value_cursors[x][y] = {}
    end
    local prefix = 'cell_' .. x .. '_' .. y .. '_' .. value_kind .. '_'
    local num_steps = params:get(prefix .. 'num_steps') or 4
    local cursor = Sequencer._user_value_cursors[x][y][value_kind] or 0
    if hold then
        cursor = util.clamp(cursor, 1, num_steps)
    else
        cursor = cursor % num_steps + 1
        Sequencer._user_value_cursors[x][y][value_kind] = cursor
    end
    local raw = params:get(prefix .. 'step_' .. cursor .. '_value')
    if value_kind == 'rate' then return Timing.rate_value(raw) end
    return raw
end

-- Set every cell's seq_mode param back to 1 (lied), its default.
-- Called from the global "reset all seq modes" params trigger.
function Sequencer.reset_all_seq_modes_to_default()
    for y = 2, 8, 2 do
        local max_x = (y == 8) and 12 or 16
        for x = 1, max_x do
            params:set(string.format('cell_%d_%d_seq_mode', x, y), 1)
        end
    end
    print('Sequencer: all seq modes reset to default')
end

return Sequencer
