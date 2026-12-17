---schicksalslied 2.1
---
---a poetry sequencer
---
---type to enter text,
---ENTER to stage,
---grid row 3/5/7 press
---to assign,
---grid row 2/4/6/8 toggle
---to fire.
---
---K1: (unused)
---K2: append history
---K3: enter
---E1: scroll history
---E2: global amp
---E3: bpm
---
---version 2.1.0

engine.name = 'Lied'

-- norns' include runs the file again on every call, so each caller would get its
-- own copy of a module, with its own state (MIDI device, active notes, ...).
-- include_once loads a module once and shares it between all files.
local modules = {}
function include_once(file)
    if modules[file] == nil then modules[file] = include(file) end
    return modules[file]
end

local Sequencer  = include_once 'lib/sequencer'
local Roles      = include_once 'lib/cell_roles'
local MusicUtil  = require 'musicutil'
local Midi       = include_once 'lib/midi_role'
local Grain      = include_once 'lib/grid_grain_params'
local VoiceParams = include_once 'lib/voice_params'
local Timing     = include_once 'lib/timing'
local MidiInput  = include_once 'lib/midi_input'
local MidiFeedback = include_once 'lib/midi_feedback'

-- ========================================================================
-- MIC MONITOR (row 8 col 16 = shortcut to the norns LEVELS monitor)
-- ========================================================================
-- norns mutes below -80 dB (util.dbamp), so that's the LED's on/off line.
local MONITOR_MUTE_BELOW_DB = -80
-- Unmute level when there's none remembered (monitor was off at load, or
-- muted from LEVELS): clearly audible, but well under unity to avoid feedback.
local MONITOR_UNMUTE_DEFAULT_DB = -12
local monitor_unmute_db = nil     -- level captured when col 16 / panic muted
local prior_monitor_action = nil  -- norns' own action; handed back in cleanup

local function monitor_is_on(db) return db >= MONITOR_MUTE_BELOW_DB end

-- Mute the monitor, remembering its level so col 16 can bring it back.
local function mute_monitor()
    local db = params:get('monitor_level')
    if monitor_is_on(db) then monitor_unmute_db = db end
    params:set('monitor_level', -math.huge)
end

-- ========================================================================
-- SAMPLE DURATION GUARD
-- ========================================================================
local MAX_SAMPLE_SEC = 600  -- 10-minute max per Sampler/OneShot buffer

-- Returns duration in seconds, or nil if the file can't be inspected.
local function file_duration(path)
    if path == nil or path == '' or path == '-' then return nil end
    local ch, samples, sr, fmt = audio.file_info(path)
    if ch == nil or samples == nil or sr == nil or sr == 0 then
        return nil
    end
    return samples / sr
end

-- Returns true if the file is safe to load (duration <= MAX_SAMPLE_SEC),
-- false otherwise. Prints a warning when rejecting.
local function check_sample_duration(label, slot, path)
    if path == nil or path == '' or path == '-' then return true end
    local dur = file_duration(path)
    if dur == nil then
        -- Couldn't inspect; let the SC side try.
        return true
    end
    if dur > MAX_SAMPLE_SEC then
        print(string.format(
            '%s %d load REJECTED: file is %.1fs (max %ds). Use a shorter sample.',
            label, slot, dur, MAX_SAMPLE_SEC))
        return false
    end
    return true
end

-- ========================================================================
-- MODULE-LEVEL LOCALS — text input + history
-- ========================================================================
local displayed_string = ""    -- live typing buffer
local my_string        = ""    -- staged line, set by ENTER and row-1 release
local history          = {}    -- typed + file-loaded lines, indexed 1..N
local history_index    = 0
local new_line         = false
local needs_restart    = false -- legacy from 1.x's FormantTriPTR install; always false in 2.0

-- ========================================================================
-- GRID + SCREEN
-- ========================================================================
local g = grid.connect()

-- Metro handles — declared here so both init() and cleanup() can see them.
local screen_metro, grid_metro, fire_decay_metro


-- grid_dirty stays a global (sequencer.lua's toggle_pause writes to it)
grid_dirty = true

-- Hotplug handlers — fire when a grid is connected/disconnected at runtime.
-- Without grid.add, if the user plugs in a grid AFTER script init, the LEDs
-- stay dark until the first grid press (which sets grid_dirty via g.key).
grid.add = function(dev)
    g = grid.connect()
    grid_dirty = true
    print('grid connected: ' .. (dev.name or 'unknown'))
end

grid.remove = function(dev)
    print('grid disconnected: ' .. (dev.name or 'unknown'))
end

-- ========================================================================
-- CROW INIT FUNCTION
-- ========================================================================
local function crow_reinit()
    crow.input[1].mode('clock')
    crow.ii.pullup(true)
    crow.ii.jf.mode(1)
    crow.ii.jf.run_mode(1)
    crow.ii.jf.tick(clock.get_tempo())
    crow.ii.wtape.timestamp(1)
    crow.ii.wtape.freq(0)
    crow.ii.wtape.play(0)
    crow.ii.wdel.mod_rate(0)
    crow.ii.wdel.mod_amount(0)
    crow.ii.wsyn.ar_mode(1)
    crow.ii.wsyn.voices(params:get('wsyn_voices') or 4)
    crow.ii.wsyn.patch(1, 1)
    crow.ii.wsyn.patch(2, 2)
    -- AR envelope action shape for crow outputs 2 and 4 (used by
    -- 'crow 1+2' and 'crow 3+4' role dispatchers); per-cell only
    -- updates the dyn.* variables, not the action string.
    crow.output[2].action = "{to(5,dyn{attack=1}), to(0,dyn{release=1})}"
    crow.output[4].action = "{to(5,dyn{attack=1}), to(0,dyn{release=1})}"
    print('crow re-initialized')
end

-- ========================================================================
-- HISTORY + TEXT FILE LOADING
-- ========================================================================
local function load_text_file(path)
    if path == nil or path == '' or path == '-' then return end
    -- A PSET can name a file that has been moved or deleted since. An error
    -- here would stop the PSET load halfway.
    local file = io.open(path)
    if file == nil then
        print('text file not found: ' .. path)
        return
    end
    local at_newest = history_index == #history
    for line in file:lines() do
        local text = line:gsub('\r$', '')  -- Windows line endings
        if #text > 0 then
            Sequencer.add_history(text)
        end
    end
    file:close()
    if at_newest then history_index = #history end
    grid_dirty = true
    redraw()
end

-- ========================================================================
-- KEYBOARD HANDLER (spec §11 — two-variable text input model)
-- ========================================================================

keyboard.char = function(character)
    if #displayed_string < 200 then
        displayed_string = displayed_string .. character
    end
end

keyboard.code = function(code, val)
    if val == 0 then return end
    if code == 'BACKSPACE' then
        displayed_string = displayed_string:sub(1, -2)
    elseif code == 'UP' then
        if #history == 0 then return end
        if new_line then
            history_index = #history - 1
            new_line = false
        else
            history_index = util.clamp(history_index - 1, 0, #history)
        end
        displayed_string = history[history_index + 1] or ""
    elseif code == 'DOWN' then
        if #history == 0 or history_index == nil then return end
        history_index = util.clamp(history_index + 1, 0, #history)
        if history_index == #history then
            displayed_string = ""
            new_line = true
        else
            displayed_string = history[history_index + 1] or ""
        end
    elseif code == 'ENTER' and #displayed_string > 0 then
        -- ENTER promotes displayed_string to my_string, adds to history,
        -- clears displayed_string (per spec §7 text input flow)
        my_string = displayed_string
        Sequencer.add_history(displayed_string)
        displayed_string = ""
        history_index = #history
        new_line = true
        grid_dirty = true
    elseif keyboard.ctrl() then
        -- Ctrl chord: remove last history entry, clear displayed_string
        Sequencer.remove_last_history()
        history_index = #history
        displayed_string = ""
        grid_dirty = true
    end
end

-- ========================================================================
-- GRID HANDLER (spec §3 + §11)
-- ========================================================================

-- Map a toggle-row cell to the params menu's state param that controls it.
-- All toggle-row cells have a state param now (sampler rate cells use the
-- per-cell `cell_X_Y_state` added by add_rate_cell_state_block; sampler
-- trigger cells use the per-slot `sampler_N_state`; row 2 + one-shots use
-- their respective per-cell/per-slot params). Used by g.key (keep params UI
-- in sync with grid) and panic (clears the UI state too).
local function state_param_id_for(x, y)
    if y == 2 then
        return 'cell_' .. x .. '_2_state'
    elseif y == 4 then
        if x % 2 == 1 then return 'sampler_' .. math.floor((x + 1) / 2) .. '_state' end
        return 'cell_' .. x .. '_' .. y .. '_state'  -- rate cell
    elseif y == 6 then
        if x % 2 == 1 then return 'sampler_' .. (math.floor((x + 1) / 2) + 8) .. '_state' end
        return 'cell_' .. x .. '_' .. y .. '_state'  -- rate cell
    elseif y == 8 then
        if x <= 12 then return 'oneshot_' .. x .. '_state'
        elseif x == 13 then return 'granular_freeze'
        elseif x == 14 then return 'mic_to_delay_state'
        elseif x == 15 then return 'granular_out_state'
        end
    end
    return nil
end

g.key = function(x, y, z)
    Sequencer.Momentary[x][y] = (z == 1)
    grid_dirty = true

    if y == 1 then
        -- History row
        if x + 16 * (y - 1) > #history then return end
        if z == 1 then
            -- Press: append history[x + 16*(y-1)] to displayed_string
            my_string = displayed_string .. history[x + 16 * (y - 1)]
            displayed_string = my_string
        else
            -- Release: check if any other row-1 buttons are still held
            local any_held = false
            for col = 1, 16 do
                if Sequencer.Momentary[col][1] then any_held = true; break end
            end
            if any_held then return end
            -- All released — set my_string from current displayed_string
            if #displayed_string > 0 then
                my_string = displayed_string
            end
            displayed_string = ""
            new_line = true
        end

    elseif y == 2 or y == 4 or y == 6 or y == 8 then
        -- Toggle row. Route through the corresponding state param when one
        -- exists so the params menu stays in sync with the grid. The state
        -- param's action handles writing Sequencer.Toggled + any side
        -- effects (ensure_allocated for row 2; engine.set_mic_amp etc. for
        -- the freeze/mic/granular toggles on row 8 cols 13-15; col 16 is
        -- the LEVELS monitor, handled first below). Cells without a
        -- state param (sampler rate cells on rows 4/6 even cols) fall back
        -- to the direct Toggled write.
        if z == 1 then
            if x == 16 and y == 8 then
                -- Row 8 col 16: mute/unmute the norns LEVELS monitor. The
                -- wrapped monitor_level action (init) updates the LED.
                if monitor_is_on(params:get('monitor_level')) then
                    mute_monitor()
                else
                    params:set('monitor_level', monitor_unmute_db or MONITOR_UNMUTE_DEFAULT_DB)
                end
            else
                local state_id = state_param_id_for(x, y)
                if state_id then
                    local cur = params:get(state_id) or 1
                    params:set(state_id, (cur == 1) and 2 or 1)
                else
                    Sequencer.Toggled[x][y] = not Sequencer.Toggled[x][y]
                end
            end
        end

    elseif y == 3 or y == 5 or y == 7 then
        -- Assign row: press assigns my_string to the cell at (x, y-1)
        if z == 1 then
            if #my_string > 0 then
                Sequencer.assign(x, y - 1, my_string)
            end
        end
    end
end

-- ========================================================================
-- GRID LED RENDERING (spec §11 brightness table)
-- ========================================================================

function grid_redraw()
    if g == nil then return end  -- no grid connected
    g:all(0)
    -- Row 1: history slots. 0 if empty, 4 if filled, 15 if held
    for x = 1, 16 do
        local idx = x  -- slot index = col for row 1
        if idx <= #history then
            g:led(x, 1, 4)
        end
        if Sequencer.Momentary[x][1] then
            g:led(x, 1, 15)
        end
    end
    -- Rows 2/4/6/8 (toggle rows): 0 idle, 15 toggled-on, 15 held.
    -- When Paused, toggled-on dims to 6.
    for x = 1, 16 do
        for y = 2, 8, 2 do
            if Sequencer.Toggled[x][y] then
                local level = Sequencer.Paused and 6 or 15
                g:led(x, y, level)
            end
            if Sequencer.Momentary[x][y] then
                g:led(x, y, 15)
            end
        end
    end
    -- Rows 3/5/7 (momentary): 4 idle, 15 held
    for x = 1, 16 do
        for y = 3, 7, 2 do
            g:led(x, y, 4)
            if Sequencer.Momentary[x][y] then
                g:led(x, y, 15)
            end
        end
    end
    g:refresh()
end

-- ========================================================================
-- SCREEN REDRAW (spec §11 two-string layout)
-- ========================================================================

function redraw()
    screen.clear()
    screen.aa(0)
    screen.line_width(1)
    screen.level(10)

    -- Input box at the bottom (y 50-64)
    screen.rect(2, 50, 125, 14)
    screen.stroke()
    screen.move(5, 59)
    screen.text("> " .. displayed_string)

    -- History items above (up to 4-5 lines, scrolling up).
    -- i == 1 is the line just before the one in the input box: draw brighter.
    for i = 1, 5 do
        if not (history_index - i >= 0) then break end
        screen.level(i == 1 and 15 or 4)
        screen.move(5, 55 - 10 * i)
        screen.text(history[history_index - i + 1] or "")
    end
    screen.level(10)  -- restore for input box

    screen.update()
end

-- ========================================================================
-- HARDWARE KEYS (K2 / K3 — K1 reserved for Norns system back/menu)
-- ========================================================================

local function panic()
    -- Clear all toggle state so the sequencer stops dispatching. Route through
    -- the state param when one exists so the params UI also reflects "off"
    -- (otherwise the menu would show stale on-state after a panic). Rate cells
    -- (rows 4/6 even cols) have no state param, so clear Toggled directly.
    for x = 1, 16 do
        for y = 2, 8, 2 do
            local state_id = state_param_id_for(x, y)
            if state_id then
                params:set(state_id, 1)  -- 1 = 'off'
            else
                Sequencer.Toggled[x][y] = false
            end
        end
    end
    -- Free SC voice instances (will be re-allocated lazily when user re-toggles cells)
    Roles.free_all()
    -- Freeing a voice also drops its settings in SC. Send them again; SC keeps
    -- them until the voice is allocated.
    for x = 1, 16 do VoiceParams.reapply_row2_cell(x) end
    -- Stop w/tape loopers mid-pass, and the loop they would have ended
    for _, clock_id in pairs(Roles.looper_running) do
        clock.cancel(clock_id)
        crow.ii.wtape.loop_active(0)
    end
    Roles.looper_running = {}
    -- Silence the persistent granular delay chain + mute hardware monitor
    engine.set_mic_amp(0)
    engine.set_granular_out_amp(0)
    engine.set_fb_amp(0)
    mute_monitor()  -- col 16 brings it back at its previous level
    -- Fully free the granular chain (frees ~50-70% baseline CPU; user must
    -- re-toggle row 8 col 14/15 to bring it back)
    engine.free_granular()
    -- That drops the feedback patch's settings too: send them again for the
    -- next time the chain is allocated
    for _, id in ipairs({ 'feedback_amp', 'feedback_balance', 'feedback_hpf',
                          'noise_inject_level', 'sine_inject_level', 'sine_inject_freq' }) do
        params:lookup_param(id):bang()
    end
    -- Hard-stop in-flight sampler and one-shot playback
    engine.silence_all_samplers()
    engine.silence_all_oneshots()
    -- Stop crow / JF
    crow.ii.jf.run(0)
    -- Stop w/tape playback explicitly
    crow.ii.wtape.play(0)
    -- Zero crow CV outputs (1..4) to halt any in-flight envelope-driven CVs.
    -- AR envelopes already release naturally; this guarantees the final value.
    for n = 1, 4 do
        crow.output[n].volts = 0
    end
    -- MIDI: send all-notes-off via Midi's tracked active-note list.
    -- Cleaner than CC123 blast — only stops notes WE sent.
    Midi.all_notes_off()
    -- Note: w/syn and w/del don't expose direct silence verbs. Their voices
    -- decay naturally via internal envelopes. Clearing Toggled (above) is
    -- the main mitigation — no new triggers will reach them.
    -- Mark grid dirty so the LEDs reflect the now-cleared toggle state
    grid_dirty = true
    print('PANIC: silenced everything')
end

function key(n, z)
    if z == 0 then return end  -- act on press, not release
    -- K1 is intentionally unhandled — Norns's system-level hold-K1-to-exit
    -- behavior is preserved; short-press K1 does nothing in this script.

    if n == 2 then
        -- K2: append the selected history line to displayed_string: the one E1
        -- put in the input box, or the newest when E1 is past the end.
        -- Mirrors the row-1 grid press semantics.
        local line = not new_line and history[history_index + 1] or history[#history]
        if line then
            my_string = displayed_string .. line
            displayed_string = my_string
            grid_dirty = true
        end

    elseif n == 3 then
        -- K3: ENTER — promote displayed_string to my_string, add to history,
        -- clear displayed_string. Same as keyboard ENTER (spec §7 text input flow).
        if #displayed_string > 0 then
            my_string = displayed_string
            Sequencer.add_history(displayed_string)
            displayed_string = ""
            history_index = #history
            new_line = true
            grid_dirty = true
        end
    end
end

function enc(n, d)
    if n == 1 then
        -- E1: scroll history. Mirrors keyboard UP/DOWN — moves history_index
        -- AND replaces displayed_string with the highlighted history line
        -- (or clears when at the past-end "new line" position).
        if #history == 0 then return end
        if new_line and d < 0 then
            -- Coming from a fresh ENTER state — jump to the last history item
            history_index = #history - 1
            new_line = false
        else
            history_index = util.clamp(history_index + d, 0, #history)
        end
        if history_index == #history then
            displayed_string = ""
            new_line = true
        else
            displayed_string = history[history_index + 1] or ""
            new_line = false
        end
        grid_dirty = true

    elseif n == 2 then
        -- E2: global amp
        params:delta('global_amp', d)

    elseif n == 3 then
        -- E3: BPM
        params:delta('clock_tempo', d)
    end
end

-- ========================================================================
-- GLOBAL RANDOMIZE
-- ========================================================================
-- Triggered by the global_randomize param. Iterates every cell + sampler +
-- one-shot + granular param and randomizes within reasonable bounds.
-- The per-family randomize functions are defined in lib/voice_params.
local function global_randomize()
    for x = 1, 16 do VoiceParams.randomize_row2_cell(x) end
    for slot = 1, 16 do VoiceParams.randomize_sampler(slot) end
    for slot = 1, 12 do VoiceParams.randomize_oneshot(slot) end
    VoiceParams.randomize_granular()
    print('GLOBAL RANDOMIZE: applied')
end

-- ========================================================================
-- PARAMS (Sub-plan C global group + full menu)
-- ========================================================================
local function add_params()
    params:add_separator('schicksalslied_top', 'SCHICKSALSLIED')

    -- ────────────────────────────────────────────────────────────────────
    -- GLOBAL GROUP (spec §9)
    -- ────────────────────────────────────────────────────────────────────
    params:add_group('global', 'global', 9)

    params:add{
        type = 'file',
        id = 'text_file',
        name = 'text file',
        action = load_text_file,
    }
    params:add{
        type = 'trigger',
        id = 'panic',
        name = 'panic',
        action = panic,
    }
    params:add{
        type = 'trigger',
        id = 'pause_resume',
        name = 'pause / resume',
        action = function() Sequencer.toggle_pause(); grid_dirty = true; end,
    }
    params:add{
        type = 'trigger',
        id = 'global_randomize',
        name = 'global randomize',
        action = function() global_randomize() end,
    }
    params:add{
        type = 'trigger',
        id = 'reset_all_seq_modes',
        name = 'reset all seq modes',
        action = function() Sequencer.reset_all_seq_modes_to_default() end,
    }
    -- Scale + root for quantizing pitched dispatchers (TriSin, Ringer, crow,
    -- JF, w/syn, w/del, MIDI). Default = chromatic + C = no quantization,
    -- matching schicksalslied 1.x's historical behavior. Built dynamically
    -- from MusicUtil.SCALES; index 1 is the special 'chromatic' (pass-through).
    -- The Roles.quantize_note helper lands in Task 2.4.
    params:add{
        type = 'option',
        id = 'scale_mode',
        name = 'scale',
        options = (function()
            local list = { 'chromatic' }
            for i = 1, #MusicUtil.SCALES do
                table.insert(list, MusicUtil.SCALES[i].name)
            end
            return list
        end)(),
        default = 1,
    }
    params:add{
        type = 'option',
        id = 'root_note',
        name = 'root note',
        options = { 'C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B' },
        default = 1,
    }
    params:add{
        type = 'control',
        id = 'global_amp',
        name = 'global amp',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 1, ''),
        action = function(v) engine.set_out_amp(v) end,
    }
    params:add{
        type = 'trigger',
        id = 'reset_all_value_modes_to_lied',
        name = 'reset all value modes to lied',
        action = function()
            -- Set every value_kind's mode to 1 (lied)
            for y = 4, 6, 2 do
                for x = 1, 15, 2 do
                    params:set(string.format('cell_%d_%d_position_mode', x, y), 1)
                    params:set(string.format('cell_%d_%d_duration_mode', x, y), 1)
                end
                for x = 2, 16, 2 do
                    params:set(string.format('cell_%d_%d_rate_mode', x, y), 1)
                end
            end
            for x = 1, 12 do
                params:set(string.format('cell_%d_8_rate_mode', x), 1)
            end
        end,
    }

    -- ────────────────────────────────────────────────────────────────────
    -- CROW GROUP (spec §8)
    -- ────────────────────────────────────────────────────────────────────
    params:add_group('crow', 'crow', 10)

    params:add{
        type = 'trigger',
        id = 'reinit_crow',
        name = 're-init crow modules',
        action = crow_reinit,
    }
    params:add{
        type = 'number',
        id = 'wsyn_voices',
        name = 'w/syn voices',
        min = 1, max = 4, default = 4,
        action = function(v) crow.ii.wsyn.voices(v) end,
    }
    params:add{
        type = 'control',
        id = 'wsyn_lpg_speed',
        name = 'w/syn lpg speed',
        controlspec = controlspec.new(-5, 5, 'lin', 0.01, 0, ''),
        action = function(v) crow.ii.wsyn.lpg_time(v) end,
    }
    params:add{
        type = 'control',
        id = 'wsyn_lpg_symmetry',
        name = 'w/syn lpg symmetry',
        controlspec = controlspec.new(-5, 5, 'lin', 0.01, 0, ''),
        action = function(v) crow.ii.wsyn.lpg_symmetry(v) end,
    }
    params:add{
        type = 'control',
        id = 'wsyn_fm_index',
        name = 'w/syn fm index',
        controlspec = controlspec.new(0, 5, 'lin', 0.01, 0, ''),
        action = function(v) crow.ii.wsyn.fm_index(v) end,
    }
    params:add{
        type = 'control',
        id = 'wsyn_fm_envelope',
        name = 'w/syn fm envelope',
        controlspec = controlspec.new(-5, 5, 'lin', 0.01, 0, ''),
        action = function(v) crow.ii.wsyn.fm_env(v) end,
    }
    params:add{
        type = 'number',
        id = 'wsyn_fm_num',
        name = 'w/syn fm num',
        min = 1, max = 16, default = 2,
        action = function(v)
            crow.ii.wsyn.fm_ratio(v, params:get('wsyn_fm_deno'))
        end,
    }
    params:add{
        type = 'number',
        id = 'wsyn_fm_deno',
        name = 'w/syn fm deno',
        min = 1, max = 16, default = 1,
        action = function(v)
            crow.ii.wsyn.fm_ratio(params:get('wsyn_fm_num'), v)
        end,
    }
    params:add{
        type = 'control',
        id = 'wdel_feedback',
        name = 'w/del feedback',
        controlspec = controlspec.new(0, 1, 'lin', 0.01, 0, ''),
        action = function(v) crow.ii.wdel.feedback(v) end,
    }
    params:add{
        type = 'control',
        id = 'wdel_filter_cutoff',
        name = 'w/del filter cutoff',
        controlspec = controlspec.new(0, 1, 'lin', 0.01, 1, ''),
        action = function(v) crow.ii.wdel.filter(v) end,
    }

    -- ────────────────────────────────────────────────────────────────────
    -- MIDI GROUP (spec §3 — MIDI role; patterned on tehn/awake.lua)
    -- ────────────────────────────────────────────────────────────────────
    params:add_group('midi', 'midi', 3)

    -- Device list built dynamically from midi.vports — option indices match
    -- vport numbers, so params:get returns a value usable directly with
    -- midi.connect(n). Built ONCE at add_params time; if the user plugs in
    -- a new device after init, they must restart the script to see it
    -- in the option list (matches awake.lua's idiom; norns doesn't expose
    -- a vport-change callback).
    params:add{
        type = 'option',
        id = 'midi_device',
        name = 'midi out device',
        options = Midi.build_device_list(),
        default = 1,
        action = function(n)
            Midi.all_notes_off()  -- clean up before switching devices
            Midi.connect_device(n)
        end,
    }
    params:add{
        type = 'number',
        id = 'midi_default_channel',
        name = 'midi default channel',  -- for cells whose channel is 'default'
        min = 1, max = 16, default = 1,
    }
    -- Global note-off delay (in seconds) for every MIDI cell. Awake uses
    -- clock-relative percentage; for schicksalslied where each cell has its
    -- own seq_mode-driven rate, an absolute-time gate is simpler than
    -- computing "percentage of next step" (which would require lookahead).
    params:add{
        type = 'control',
        id = 'midi_gate_time',
        name = 'midi gate time',
        controlspec = controlspec.new(0.01, 5, 'exp', 0.001, 0.1, 's'),
    }

    -- ────────────────────────────────────────────────────────────────────
    -- MIDI INPUT GROUP (keyboard plays a separate TriSin or Ringer voice)
    -- ────────────────────────────────────────────────────────────────────
    -- Counts: 3 setup (device, channel, role)
    --       + 8 shared (amp, amp_slew, pan, pan_slew, dry_send, reverb_send, delay_send, granular_send)
    --       + 16 TriSin-only (FM ratios + index/iscale, attack/release + curves, fm env ×4, cutoff, cutoff_env, resonance, freq_slew)
    --       + 1 Ringer-only (decay)
    -- Total: 28
    params:add_group('midi_input', 'midi input', 28)

    params:add{
        type = 'option',
        id = 'midi_input_device',
        name = 'midi in device',
        options = MidiInput.build_device_list(),
        default = 1,
        action = function(n) MidiInput.connect_device(n) end,
    }
    params:add{
        type = 'number',
        id = 'midi_input_channel',
        name = 'midi in channel (0=omni)',
        min = 0, max = 16, default = 0,
    }
    params:add{
        type = 'option',
        id = 'midi_input_role',
        name = 'midi in role',
        options = { 'TriSin', 'Ringer' },
        default = 1,
        action = function(idx) MidiInput.set_role(idx) end,
    }

    -- Shared voice params (apply to both TriSin and Ringer)
    params:add{
        type = 'control', id = 'midi_input_amp', name = 'midi in amp',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 0.5, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'amp', v); engine.ringer_set_param(MidiInput.CELL_ID, 'amp', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_amp_slew', name = 'midi in amp slew',
        controlspec = controlspec.new(0, 5, 'lin', 0.01, 0.05, 's'),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'amp_slew', v); engine.ringer_set_param(MidiInput.CELL_ID, 'amp_slew', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_pan', name = 'midi in pan',
        controlspec = controlspec.new(-1, 1, 'lin', 0.01, 0, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'pan', v); engine.ringer_set_param(MidiInput.CELL_ID, 'pan', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_pan_slew', name = 'midi in pan slew',
        controlspec = controlspec.new(0, 5, 'lin', 0.01, 0.5, 's'),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'pan_slew', v); engine.ringer_set_param(MidiInput.CELL_ID, 'pan_slew', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_dry_send', name = 'midi in dry send',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 1, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'dry_send', v); engine.ringer_set_param(MidiInput.CELL_ID, 'dry_send', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_reverb_send', name = 'midi in reverb send',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 0, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'reverb_send', v); engine.ringer_set_param(MidiInput.CELL_ID, 'reverb_send', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_delay_send', name = 'midi in delay send',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 0, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'delay_send', v); engine.ringer_set_param(MidiInput.CELL_ID, 'delay_send', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_granular_send', name = 'midi in granular send',
        controlspec = controlspec.new(0, 1, 'lin', 0.01, 0, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'granular_send', v); engine.ringer_set_param(MidiInput.CELL_ID, 'granular_send', v) end,
    }

    -- TriSin-only params (no-op on Ringer instance, but harmless via pending cache)
    params:add{
        type = 'control', id = 'midi_input_fm_carrier_ratio', name = 'midi in fm carrier ratio',
        controlspec = controlspec.new(0.1, 16, 'lin', 0.01, 1, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'cRatio', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_fm_modulator_ratio', name = 'midi in fm modulator ratio',
        controlspec = controlspec.new(0.1, 16, 'lin', 0.01, 1, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'mRatio', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_fm_index', name = 'midi in fm index',
        controlspec = controlspec.new(0, 20, 'lin', 0.01, 1, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'index', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_fm_iscale', name = 'midi in fm iScale',
        controlspec = controlspec.new(0.1, 20, 'lin', 0.01, 5, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'iScale', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_attack', name = 'midi in attack',
        controlspec = controlspec.new(0, 5, 'lin', 0.01, 0, 's'),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'attack', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_release', name = 'midi in release',
        controlspec = controlspec.new(0, 10, 'lin', 0.01, 0.4, 's'),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'release', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_attack_curve', name = 'midi in attack curve',
        controlspec = controlspec.new(-10, 10, 'lin', 0.1, 4, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'cAtk', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_release_curve', name = 'midi in release curve',
        controlspec = controlspec.new(-10, 10, 'lin', 0.1, -4, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'cRel', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_fm_env_attack', name = 'midi in fm env attack',
        controlspec = controlspec.new(0, 5, 'lin', 0.01, 0, 's'),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'iattack', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_fm_env_release', name = 'midi in fm env release',
        controlspec = controlspec.new(0, 10, 'lin', 0.01, 0.4, 's'),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'irelease', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_fm_env_attack_curve', name = 'midi in fm env atk curve',
        controlspec = controlspec.new(-10, 10, 'lin', 0.1, 4, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'ciAtk', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_fm_env_release_curve', name = 'midi in fm env rel curve',
        controlspec = controlspec.new(-10, 10, 'lin', 0.1, -4, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'ciRel', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_cutoff', name = 'midi in cutoff',
        controlspec = controlspec.new(20, 18000, 'exp', 1, 8000, 'Hz'),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'cutoff', v) end,
    }
    params:add{
        type = 'number', id = 'midi_input_cutoff_env', name = 'midi in cutoff env',
        min = 0, max = 1, default = 1,
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'cutoff_env', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_resonance', name = 'midi in resonance',
        controlspec = controlspec.new(0, 4, 'lin', 0.01, 3, ''),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'resonance', v) end,
    }
    params:add{
        type = 'control', id = 'midi_input_freq_slew', name = 'midi in freq slew',
        controlspec = controlspec.new(0, 5, 'lin', 0.01, 0, 's'),
        action = function(v) engine.trisin_set_param(MidiInput.CELL_ID, 'freq_slew', v) end,
    }

    -- Ringer-only param
    params:add{
        type = 'control', id = 'midi_input_decay', name = 'midi in decay',
        controlspec = controlspec.new(0.1, 20, 'lin', 0.01, 3, ''),
        action = function(v) engine.ringer_set_param(MidiInput.CELL_ID, 'index', v) end,
    }

    -- ────────────────────────────────────────────────────────────────────
    -- GRANULAR DELAY GROUP (spec §6)
    -- ────────────────────────────────────────────────────────────────────
    Grain.add_params()
    -- Master amps live in the granular_delay group too: they're its last
    -- 2 params (Grain.add_params' group count includes them), so they show
    -- at the bottom of the group, not under its 'master amps' separator.
    -- Each amp pushes to SC live only while its state toggle (row 8 col
    -- 14/15) is on; when off, the knob just stores the value the toggle
    -- will send on its next switch-on (so turning a knob never re-opens a
    -- path the toggle closed, and never allocates the granular chain).
    params:add{
        type = 'control',
        id = 'mic_to_delay_amp',
        name = 'mic to delay amp',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 0.5, ''),
        action = function(v)
            if params:get('mic_to_delay_state') == 2 then engine.set_mic_amp(v) end
        end,
    }
    params:add{
        type = 'control',
        id = 'granular_out_amp',
        name = 'granular out amp',
        controlspec = controlspec.new(0, 1, 'lin', 0.01, 0.3, ''),
        action = function(v)
            if params:get('granular_out_state') == 2 then engine.set_granular_out_amp(v) end
        end,
    }

    -- ────────────────────────────────────────────────────────────────────
    -- MASTER FX GROUP — delay + reverb controls
    -- ────────────────────────────────────────────────────────────────────
    params:add_group('master_fx', 'master fx', 9)

    -- Beat-sync options for the delay tap. Monotonic by value so encoder
    -- scrolling moves smoothly through musically related divisions:
    -- standard binary, triplets (1/3, 2/3, 4/3, 8/3), dotted (3/16, 3/8, 3/4,
    -- 3/2, 3), and odd-numbered beats (3, 5, 7) for polyrhythmic delays.
    -- Capped at 8 beats: CombL.ar in lib/Lied.sc has maxdelaytime = 8s, so
    -- 8-beat sync fits at any tempo down to 60 BPM (8 × 60/60 = 8s).
    local DELAY_SYNC_LABELS = {
        'free', '1/16', '1/12', '1/8', '1/6', '3/16', '1/4', '1/3', '3/8',
        '1/2', '2/3', '3/4', '1', '4/3', '3/2', '2', '8/3', '3', '4', '5',
        '6', '7', '8',
    }
    local DELAY_SYNC_BEATS = {
        1/16, 1/12, 1/8, 1/6, 3/16, 1/4, 1/3, 3/8,
        1/2, 2/3, 3/4, 1, 4/3, 3/2, 2, 8/3, 3, 4, 5,
        6, 7, 8,
    }
    params:add{
        type = 'option',
        id = 'delay_sync',
        name = 'delay sync',
        options = DELAY_SYNC_LABELS,
        default = 1,  -- 'free'
        action = function(idx)
            if idx == 1 then  -- free
                params:show('delay_time')
                engine.set_delay_time(params:get('delay_time'))
            else
                params:hide('delay_time')
                local beats = DELAY_SYNC_BEATS[idx - 1]
                engine.set_delay_time(beats * clock.get_beat_sec())
            end
            _menu.rebuild_params()
        end,
    }
    params:add{
        type = 'control',
        id = 'delay_time',
        name = 'delay time',
        controlspec = controlspec.new(0.01, 8, 'lin', 0.01, 0.3, 's'),
        action = function(v)
            if params:get('delay_sync') == 1 then  -- only apply in free mode
                engine.set_delay_time(v)
            end
            -- in beat-sync modes, delay_sync's action is the authority
        end,
    }
    params:add{
        type = 'control',
        id = 'delay_decay',
        name = 'delay decay',
        -- CombL decay time: seconds for the echoes to fall 60 dB, so the
        -- feedback per repeat is 0.001^(delay_time / decay). Up to 60 s so
        -- long delay times can still ring on; exp so each detent is ~9%
        -- at both ends of the range.
        controlspec = controlspec.new(0.01, 60, 'exp', 0.01, 0.5, 's'),
        action = function(v) engine.set_delay_decay(v) end,
    }
    params:add{
        type = 'control',
        id = 'delay_amp',
        name = 'delay amp',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 1, ''),
        action = function(v) engine.set_delay_amp(v) end,
    }
    params:add{
        type = 'control',
        id = 'delay_to_reverb_send',
        name = 'delay to reverb send',
        controlspec = controlspec.new(0, 1, 'lin', 0.01, 1, ''),
        action = function(v) engine.set_delay_to_reverb_send(v) end,
    }
    params:add{
        type = 'control',
        id = 'delay_to_dry_send',
        name = 'delay → dry send',
        controlspec = controlspec.new(0, 1, 'lin', 0.01, 0, ''),
        action = function(v) engine.set_delay_to_dry_send(v) end,
    }
    params:add{
        type = 'control',
        id = 'reverb_room',
        name = 'reverb room',
        controlspec = controlspec.new(0, 1, 'lin', 0.01, 0.5, ''),
        action = function(v) engine.set_reverb_room(v) end,
    }
    params:add{
        type = 'control',
        id = 'reverb_damp',
        name = 'reverb damp',
        controlspec = controlspec.new(0, 1, 'lin', 0.01, 0.5, ''),
        action = function(v) engine.set_reverb_damp(v) end,
    }
    params:add{
        type = 'control',
        id = 'reverb_amp',
        name = 'reverb amp',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 1, ''),
        action = function(v) engine.set_reverb_amp(v) end,
    }

    -- ────────────────────────────────────────────────────────────────────
    -- ROW-2 CELLS GROUP (16 cells × 49 params + 5 bulk = 789)
    -- Each cell: 1 separator + 1 state + 1 role + 1 string + 15 seq_mode + 10 shared + 16 TriSin + 1 Ringer + 1 MIDI + 1 randomize + 1 unused = 49
    -- shared: amp, amp_slew, pan, pan_slew, polyphony, dry_send, reverb_send, delay_send, granular_send, hz_offset
    -- bulk: all Sine, all TriSin, all Ringer, default mix, randomize roles
    -- ────────────────────────────────────────────────────────────────────
    params:add_group('row_2_cells', 'synths', 16 * 49 + 5)
    do
        for x = 1, 16 do
            params:add_separator('row_2_cell_' .. x .. '_separator', 'cell ' .. x)
            VoiceParams.add_row2_cell_block(x)
        end
        params:add{
            type = 'trigger',
            id = 'row_2_set_all_sine',
            name = 'synths: all Sine',
            action = function()
                for x = 1, 16 do params:set('cell_' .. x .. '_2_role', 1) end
            end,
        }
        params:add{
            type = 'trigger',
            id = 'row_2_set_all_trisin',
            name = 'synths: all TriSin',
            action = function()
                for x = 1, 16 do params:set('cell_' .. x .. '_2_role', 2) end
            end,
        }
        params:add{
            type = 'trigger',
            id = 'row_2_set_all_ringer',
            name = 'synths: all Ringer',
            action = function()
                for x = 1, 16 do params:set('cell_' .. x .. '_2_role', 3) end
            end,
        }
        params:add{
            type = 'trigger',
            id = 'row_2_set_default_mix',
            name = 'synths: default mix',
            action = function()
                for x = 1, 16 do
                    params:set('cell_' .. x .. '_2_role',
                        VoiceParams._default_role_index(x))
                end
            end,
        }
        params:add{
            type = 'trigger',
            id = 'row_2_randomize_roles',
            name = 'synths: randomize roles',
            action = function()
                for x = 1, 16 do
                    params:set('cell_' .. x .. '_2_role', math.random(1, #Roles.ENUM))
                end
            end,
        }
    end

    -- ────────────────────────────────────────────────────────────────────
    -- LOOPING SAMPLERS GROUP
    -- Each slot: 1 sep + 1 file + 13 voice + 1 trigger-cell sep + 1 trigger string
    --            + 15 trigger seq_mode + 13 position value_mode + 13 duration value_mode
    --            + 1 rate-cell sep + 1 rate state + 1 rate string + 15 rate seq_mode
    --            + 13 rate value_mode = 89
    -- voice: state + amp, amp_slew, cutoff, resonance, pan, pan_slew, polyphony,
    --        dry_send, reverb_send, delay_send, granular_send, randomize = 13
    -- 16 slots × 89 + 4 bulk triggers = 1428
    -- ────────────────────────────────────────────────────────────────────
    params:add_group('samplers', 'looping samplers', 16 * 89 + 4)
    do
        for slot = 1, 16 do
            local trigger_col, trigger_row, rate_col, rate_row
            if slot <= 8 then
                trigger_col = (slot * 2) - 1
                trigger_row = 4
                rate_col    = slot * 2
                rate_row    = 4
            else
                trigger_col = ((slot - 8) * 2) - 1
                trigger_row = 6
                rate_col    = (slot - 8) * 2
                rate_row    = 6
            end

            params:add_separator('sampler_' .. slot .. '_separator', 'looping sampler ' .. slot)
            params:add{
                type = 'file',
                id = 'sampler_' .. slot .. '_file',
                name = 'looping sampler ' .. slot .. ' file',
                action = function(path)
                    if path == nil or path == '' or path == '-' then
                        engine.sampler_clear(slot)
                    elseif check_sample_duration('looping sampler', slot, path) then
                        engine.sampler_load(slot, path)
                        -- Load creates a fresh SC instance at SynthDef defaults;
                        -- push current Lua param values so they survive reloads.
                        VoiceParams.reapply_sampler(slot)
                    else
                        -- Rejected (warning printed): clear rather than keep
                        -- playing the previous sample under this file's name.
                        engine.sampler_clear(slot)
                    end
                end,
            }
            VoiceParams.add_sampler_block(slot)  -- 9 voice params

            params:add_separator(
                string.format('sampler_%d_trigger_cell_separator', slot),
                string.format('trigger cell (%d,%d)', trigger_col, trigger_row))
            VoiceParams.add_cell_string_block(trigger_col, trigger_row)           -- 1
            VoiceParams.add_cell_seq_mode_block(trigger_col, trigger_row)         -- 15
            VoiceParams.add_cell_value_mode_block(trigger_col, trigger_row, 'position', 0, 0.9)   -- 13
            VoiceParams.add_cell_value_mode_block(trigger_col, trigger_row, 'duration', 0.001, 1.0) -- 13

            params:add_separator(
                string.format('sampler_%d_rate_cell_separator', slot),
                string.format('rate cell (%d,%d)', rate_col, rate_row))
            VoiceParams.add_rate_cell_state_block(rate_col, rate_row)             -- 1
            VoiceParams.add_cell_string_block(rate_col, rate_row)                 -- 1
            VoiceParams.add_cell_seq_mode_block(rate_col, rate_row)               -- 15
            VoiceParams.add_cell_value_mode_block(rate_col, rate_row, 'rate', -16, 16)            -- 13
        end

        -- 4 bulk triggers
        params:add{
            type = 'trigger',
            id = 'samplers_randomize_all',
            name = 'randomize all looping samplers',
            action = function()
                for slot = 1, 16 do VoiceParams.randomize_sampler(slot) end
            end,
        }
        params:add{
            type = 'trigger',
            id = 'randomize_all_sampler_positions',
            name = 'randomize all looping sampler positions',
            action = function()
                for y = 4, 6, 2 do
                    for x = 1, 15, 2 do
                        params:set(string.format('cell_%d_%d_position_fixed_value', x, y),
                            math.random() * 0.9)  -- the param's range is 0..0.9
                    end
                end
            end,
        }
        params:add{
            type = 'trigger',
            id = 'randomize_all_sampler_durations',
            name = 'randomize all looping sampler durations',
            action = function()
                for y = 4, 6, 2 do
                    for x = 1, 15, 2 do
                        params:set(string.format('cell_%d_%d_duration_fixed_value', x, y),
                            0.001 + math.random() * 0.999)
                    end
                end
            end,
        }
        params:add{
            type = 'trigger',
            id = 'randomize_all_sampler_rates',
            name = 'randomize all looping sampler rates',
            action = function()
                for y = 4, 6, 2 do
                    for x = 2, 16, 2 do
                        params:set(string.format('cell_%d_%d_rate_fixed_value', x, y),
                            math.random(#Timing.RATE_OPTIONS))
                    end
                end
            end,
        }
    end

    -- ────────────────────────────────────────────────────────────────────
    -- ONE-SHOT SAMPLERS GROUP
    -- Each slot: 1 separator + 1 source + 1 file + 14 folder/accent + 13 voice
    --           + 1 string + 15 seq_mode + 13 rate value_mode = 59
    -- folder/accent: folder, sample_select, accent_mode, accent_length,
    --                accent_step_1..8, accent_boost, accent_unaccent = 14
    -- voice: state + amp, amp_slew, cutoff, resonance, pan, pan_slew, polyphony,
    --        dry_send, reverb_send, delay_send, granular_send, randomize = 13
    -- 12 slots × 59 + 2 bulk triggers = 710
    -- ────────────────────────────────────────────────────────────────────
    params:add_group('one_shot_samplers', 'one-shot samplers', 12 * 59 + 2)
    do
        for slot = 1, 12 do
            params:add_separator('oneshot_' .. slot .. '_separator', 'one-shot ' .. slot)
            VoiceParams.add_oneshot_source_param(slot)                        -- 1
            params:add{
                type = 'file',
                id = 'oneshot_' .. slot .. '_file',
                name = 'one-shot ' .. slot .. ' file',
                action = function(path)
                    -- Only the param 'source' selects reaches the engine
                    -- (see VoiceParams.load_selected_oneshot).
                    if params:get('oneshot_' .. slot .. '_source') ~= 1 then return end
                    if path == nil or path == '' or path == '-' then
                        VoiceParams.clear_oneshot(slot)
                    elseif check_sample_duration('one-shot', slot, path) then
                        if VoiceParams.claim_oneshot_source(slot, 'file', path, 1) then
                            engine.oneshot_load(slot, path)
                            VoiceParams.reapply_oneshot(slot)
                        end
                    else
                        -- Rejected (warning printed): clear rather than keep
                        -- playing the previous sample under this file's name.
                        VoiceParams.clear_oneshot(slot)
                    end
                end,
            }
            VoiceParams.add_oneshot_folder_and_accent_params(slot)            -- 14
            VoiceParams.add_oneshot_block(slot)                               -- 13
            VoiceParams.add_cell_string_block(slot, 8)                        -- 1
            VoiceParams.add_cell_seq_mode_block(slot, 8)                      -- 15
            VoiceParams.add_cell_value_mode_block(slot, 8, 'rate', -16, 16)   -- 13
        end

        -- 2 bulk triggers
        params:add{
            type = 'trigger',
            id = 'oneshots_randomize_all',
            name = 'randomize all one-shots',
            action = function()
                for slot = 1, 12 do VoiceParams.randomize_oneshot(slot) end
            end,
        }
        params:add{
            type = 'trigger',
            id = 'randomize_all_oneshot_rates',
            name = 'randomize all one-shot rates',
            action = function()
                for x = 1, 12 do
                    params:set(string.format('cell_%d_8_rate_fixed_value', x),
                        math.random(#Timing.RATE_OPTIONS))
                end
            end,
        }
    end

    -- ────────────────────────────────────────────────────────────────────
    -- LFOs — 4 separate top-level groups (one per category) so Norns's UI
    -- doesn't freeze when scrolling through 4000+ entries in a single group.
    -- ────────────────────────────────────────────────────────────────────
    do
        local LiedLfos = include_once 'lib/lied_lfos'
        LiedLfos.add_row_2_lfos_group()
        LiedLfos.add_sampler_lfos_group()
        LiedLfos.add_oneshot_lfos_group()
        LiedLfos.add_crow_lfos_group()
    end

end

-- ========================================================================
-- INIT
-- ========================================================================
function init()
    Sequencer.init()
    Roles.init()
    Roles.Sequencer = Sequencer
    Sequencer.dispatch_fn = function(x, y) Roles.dispatch(x, y) end

    -- voice_params.lua and grid_grain_params.lua reach the sequencer through
    -- this global.
    _G.GlobalSequencer = Sequencer

    -- Make Sequencer.history alias schicksalslied's local `history` table so
    -- the cell string params (built in voice_params, consumed in sequencer)
    -- share state with the keyboard/grid history flow. Then install the
    -- params-side hooks via bind_sequencer BEFORE add_params so closures in
    -- add_cell_string_block resolve correctly.
    Sequencer.history = history
    VoiceParams.bind_sequencer(Sequencer)

    add_params()

    -- PSET sidecar: history[] and Sequencer._cell_assigned_strings are
    -- script-side tables, NOT params, so the built-in PSET round-trip drops
    -- them. Without this, cell_X_Y_string params would re-load their saved
    -- option indices but the lookup into Seq.history would yield nil and the
    -- cells would end up empty. We write/read a sibling `<pset>.lieddata`
    -- file alongside the PSET on save/load/delete.
    local function sidecar_path(pset_filename)
        return pset_filename .. '.lieddata'
    end
    params.action_write = function(filename, _name, _pset_number)
        local data = {
            history = history,
            assigned = Sequencer._cell_assigned_strings,
        }
        tab.save(data, sidecar_path(filename))
    end
    params.action_read = function(filename, _silent, _pset_number)
        local path = sidecar_path(filename)
        local data = util.file_exists(path) and tab.load(path) or nil
        if type(data) == 'table' then
            for i = #history, 1, -1 do history[i] = nil end
            if type(data.history) == 'table' then
                for i, s in ipairs(data.history) do history[i] = s end
            end
            history_index = #history
            -- Clear stale assignments, then route each saved entry through
            -- Sequencer.assign so the live Seq[x][y] Sequins gets :settable'd
            -- (display state alone isn't enough — playback reads Seq directly).
            for k in pairs(Sequencer._cell_assigned_strings) do
                Sequencer._cell_assigned_strings[k] = nil
            end
            if type(data.assigned) == 'table' then
                for k, s in pairs(data.assigned) do
                    local cx, cy = k:match('^(%d+)_(%d+)$')
                    if cx and cy then
                        Sequencer.assign(tonumber(cx), tonumber(cy), s, true)
                    end
                end
            end
        end
        -- Refresh unconditionally: legacy PSETs (no sidecar) may have set
        -- cell_X_Y_string option indices that point into a now-empty option
        -- list — refresh snaps them back to (none) to match actual cell state.
        VoiceParams.refresh_all_cell_string_params()
        grid_dirty = true
        -- Send every MIDI-mapped value again so controllers match the PSET.
        MidiFeedback.resend()
    end
    params.action_delete = function(filename, _name, _pset_number)
        local path = sidecar_path(filename)
        if util.file_exists(path) then os.execute('rm "' .. path .. '"') end
    end

    params:bang()

    -- Push initial beat_sec to SC, then re-push on every clock_tempo change.
    -- IMPORTANT: params:set_action REPLACES the existing action. Norns's
    -- built-in clock_tempo action is the one that actually updates the
    -- running clock; if we replace without calling it, params:set('clock_tempo')
    -- updates the displayed value but the actual clock never changes — and
    -- clock.get_tempo() / clock.get_beat_sec() keep returning stale values.
    -- Solution: capture the prior action and call it first from our wrapper.
    engine.set_beat_sec(clock.get_beat_sec())
    do
        local p = params:lookup_param('clock_tempo')
        local prior = p and p.action or nil
        params:set_action('clock_tempo', function(bpm)
            if prior then prior(bpm) end  -- update the actual clock first
            engine.set_beat_sec(clock.get_beat_sec())
            if params.lookup['delay_sync'] ~= nil and params:get('delay_sync') ~= 1 then
                -- bang, not set: setting the same value again does nothing
                params:lookup_param('delay_sync'):bang()
            end
        end)
    end

    Midi.init()

    -- Row 8 col 16 ↔ LEVELS monitor_level: wrap norns' own action so the
    -- LED follows changes made anywhere (grid, LEVELS menu, panic).
    prior_monitor_action = params:lookup_param('monitor_level').action
    params:set_action('monitor_level', function(db)
        if prior_monitor_action then prior_monitor_action(db) end
        Sequencer.Toggled[16][8] = monitor_is_on(db)
        grid_dirty = true
    end)
    Sequencer.Toggled[16][8] = monitor_is_on(params:get('monitor_level'))

    -- After params:bang, force-fire each cell role action so initial visibility
    -- is correct (params:bang fires actions but params:hide may not propagate
    -- to the menu redraw on first boot — explicitly re-setting each role does).
    for x = 1, 16 do
        local role_idx = params:get('cell_' .. x .. '_2_role')
        params:set('cell_' .. x .. '_2_role', role_idx)
    end

    -- Refresh one-shot source and accent visibility
    for slot = 1, 12 do
        VoiceParams._update_oneshot_visibility(slot)
    end

    -- Refresh seq_mode visibility for all sequencer-enabled cells.
    -- Row 8 cols 13-16 are granular/mic toggles (NOT sequencer cells),
    -- so they have no seq_mode params — skip them.
    for y = 2, 8, 2 do
        local max_x = (y == 8) and 12 or 16
        for x = 1, max_x do
            local mode_idx = params:get('cell_' .. x .. '_' .. y .. '_seq_mode')
            params:set('cell_' .. x .. '_' .. y .. '_seq_mode', mode_idx)
        end
    end
    -- Refresh value_mode visibility (sampler trigger cells)
    for y = 4, 6, 2 do
        for x = 1, 15, 2 do
            for _, kind in ipairs({ 'position', 'duration' }) do
                local pid = 'cell_' .. x .. '_' .. y .. '_' .. kind .. '_mode'
                params:set(pid, params:get(pid))
            end
        end
        for x = 2, 16, 2 do
            local pid = 'cell_' .. x .. '_' .. y .. '_rate_mode'
            params:set(pid, params:get(pid))
        end
    end
    for x = 1, 12 do
        local pid = 'cell_' .. x .. '_8_rate_mode'
        params:set(pid, params:get(pid))
    end

    Sequencer.start_all_clocks()

    -- Screen redraw timer at 15fps
    screen_metro = metro.init()
    screen_metro.time = 1/15
    screen_metro.event = function() redraw() end
    screen_metro:start()

    -- Grid redraw timer at 30fps
    grid_metro = metro.init()
    grid_metro.time = 1/30
    grid_metro.event = function()
        if grid_dirty then
            grid_redraw()
            grid_dirty = false
        end
    end
    grid_metro:start()

    -- Fire-decay tick for LED flash on currently-firing cells (15fps)
    fire_decay_metro = metro.init()
    fire_decay_metro.time = 1/15
    fire_decay_metro.event = function()
        for x = 1, 16 do
            for y = 2, 8, 2 do
                if Sequencer.Fire_Decay[x][y] > 0 then
                    Sequencer.Fire_Decay[x][y] = Sequencer.Fire_Decay[x][y] - 1
                    grid_dirty = true
                end
            end
        end
    end
    fire_decay_metro:start()

    crow_reinit()

    -- MIDI-mapped controllers (PARAMETERS > MAP) follow param changes from
    -- anywhere: menu, PSET, grid, LFOs. The first pass sends every value.
    MidiFeedback.init()

    print('schicksalslied 2.1 ready')
end

-- ========================================================================
-- CLEANUP
-- ========================================================================
function cleanup()
    MidiFeedback.cleanup()
    Sequencer.stop_all_clocks()
    Midi.all_notes_off()
    Roles.free_all()
    -- Hand monitor_level its own action back. The level itself stays where
    -- the user left it: col 16 is just a shortcut to the LEVELS setting.
    if prior_monitor_action then
        params:set_action('monitor_level', prior_monitor_action)
    end
    if screen_metro then screen_metro:stop() end
    if grid_metro then grid_metro:stop() end
    if fire_decay_metro then fire_decay_metro:stop() end
    g:all(0)
    g:refresh()
end
