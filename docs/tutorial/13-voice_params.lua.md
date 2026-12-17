# Chapter 13 — `lib/voice_params.lua`

The per-voice / per-cell parameter declaration module. **1,325 source lines** — the largest Lua file in the project. This is where the user-facing params menu structure gets defined, one block helper at a time.

The file is mostly **block helpers**: functions that declare 9-90 params each, called from `schicksalslied.lua:add_params()` in a loop. The patterns repeat heavily, so this chapter establishes each pattern once and then summarizes repeated instances. Reading top-to-bottom, you'll see: how a per-slot sampler block is built (the canonical pattern), how it gets specialized for one-shots, how row-2 voice cells extend the pattern with role-aware dispatch, how dynamic visibility hides irrelevant params based on mode selection, how option-type Timing params replace continuous controlspecs for musical-grid timing, how `include_once` gives every file the same `Roles` table while `_G.GlobalSequencer` still reaches the sequencer, how the action-wrapper pattern extends Norns's built-in clock_tempo action, and how the per-cell string assignment param makes the script fully gridless-capable.

This chapter assumes chapter 09's coverage of params (cross-include identity in particular), chapter 11's value-mode and Timing distinction, and chapter 12's `cell_id` and role plumbing.

## Header and imports

```lua
-- lib/voice_params.lua — helpers for building per-voice / per-cell param blocks
-- Spec §5 (samplers + one-shots), §9 (row-2 voices)

local Roles  = include_once 'lib/cell_roles'
local Midi   = include_once 'lib/midi_role'
local Grain  = include_once 'lib/grid_grain_params'
local Timing = include_once 'lib/timing'

local VoiceParams = {}
```

**Lines 1-9**: file header + four imports + module table.

`include_once` is a global function defined at the top of `schicksalslied.lua` (it is not norns' own function). It loads a file once per script load and hands every file the same table, so **these references ARE the same tables that `schicksalslied.lua` and the other files hold** (chapter 09 covers why plain `include` doesn't do this). State shared with the rest of the script, such as `Roles.cell_role` and `Roles.polyphony`, is therefore written straight through the local `Roles`. The one exception is the sequencer: this file doesn't hold it as a local, so the actions reach it at call time through `_G.GlobalSequencer`.

`Timing`, `Midi` and `Grain` are used locally for their function exports.

## The sampler block (canonical example: `add_sampler_block`)

Declared once per sampler slot. Called from `schicksalslied.lua:add_params()` in a loop `for slot = 1, 16 do VoiceParams.add_sampler_block(slot) end`.

### The state param

```lua
function VoiceParams.add_sampler_block(slot)
    do
        local trigger_col, trigger_row
        if slot <= 8 then
            trigger_col, trigger_row = (slot * 2) - 1, 4
        else
            trigger_col, trigger_row = ((slot - 8) * 2) - 1, 6
        end
        params:add{
            type = 'option',
            id = 'sampler_' .. slot .. '_state',
            name = 'looping sampler ' .. slot .. ' state',
            options = { 'off', 'on' },
            default = 1,
            action = function(idx)
                _G.GlobalSequencer.Toggled[trigger_col][trigger_row] = (idx == 2)
                grid_dirty = true
            end,
        }
    end
```

**Lines 16-36**: the state toggle for the slot's trigger cell. Wrapped in a `do ... end` block to scope the `trigger_col`, `trigger_row` locals — they're used inside the action closure and not needed outside.

The slot-to-(col,row) mapping:
- Slots 1-8 → trigger cells in row 4 at odd columns: slot 1 → (1, 4), slot 2 → (3, 4), ..., slot 8 → (15, 4).
- Slots 9-16 → trigger cells in row 6 at odd columns: slot 9 → (1, 6), slot 10 → (3, 6), ..., slot 16 → (15, 6).

The math `(slot * 2) - 1` gives 1, 3, 5, 7, 9, 11, 13, 15 for slot 1..8. For slots 9-16, `((slot - 8) * 2) - 1` gives the same odd-column pattern but in row 6.

The action: write `Toggled[col][row] = (idx == 2)` (on if option index 2 = 'on') and mark grid dirty. This is the parity with the grid press handler — both paths converge on writing the Toggled table.

`★ Insight ─────────────────────────────────────`
**The state param + action is what makes "grid press" and "MIDI knob" equivalent operations.** A grid press calls `params:set('sampler_5_state', 2)`. A MIDI controller mapped to the state param does the same. The action runs in both cases, writing the Toggled flag and updating the grid. There's no separate code path for "grid-driven toggle" vs "MIDI-driven toggle" — they converge here.

**The `do ... end` block scoping for trigger_col/row** is a small but important style detail. Without it, those locals would be visible throughout the function — confusing because they're only relevant to this one action. With the scoping, the locals are clearly tied to just this param.
`─────────────────────────────────────────────────`

### The continuous params (amp, cutoff, etc.)

```lua
    params:add{
        type = 'control',
        id = 'sampler_' .. slot .. '_amp',
        name = 'sampler ' .. slot .. ' amp',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 0.5, ''),
        action = function(v) engine.sampler_set_param(slot, 'amp', v) end,
    }
    params:add{
        type = 'control',
        id = 'sampler_' .. slot .. '_amp_slew',
        name = 'sampler ' .. slot .. ' amp slew',
        controlspec = controlspec.new(0, 5, 'lin', 0.01, 0.05, 's'),
        action = function(v) engine.sampler_set_param(slot, 'amp_slew', v) end,
    }
    params:add{
        type = 'control',
        id = 'sampler_' .. slot .. '_cutoff',
        name = 'sampler ' .. slot .. ' cutoff',
        controlspec = controlspec.new(20, 18000, 'exp', 1, 12000, 'Hz'),
        action = function(v) engine.sampler_set_param(slot, 'cutoff', v) end,
    }
    params:add{
        type = 'control',
        id = 'sampler_' .. slot .. '_resonance',
        name = 'sampler ' .. slot .. ' resonance',
        controlspec = controlspec.new(0, 4, 'lin', 0.01, 1, ''),
        action = function(v) engine.sampler_set_param(slot, 'resonance', v) end,
    }
    params:add{
        type = 'control',
        id = 'sampler_' .. slot .. '_pan',
        name = 'sampler ' .. slot .. ' pan',
        controlspec = controlspec.new(-1, 1, 'lin', 0.01, 0, ''),
        action = function(v) engine.sampler_set_param(slot, 'pan', v) end,
    }
    params:add{
        type = 'control',
        id = 'sampler_' .. slot .. '_pan_slew',
        name = 'sampler ' .. slot .. ' pan slew',
        controlspec = controlspec.new(0, 5, 'lin', 0.01, 1, 's'),
        action = function(v) engine.sampler_set_param(slot, 'pan_slew', v) end,
    }
```

**Lines 37-78**: six identical-shape continuous params (amp, amp_slew, cutoff, resonance, pan, pan_slew). The pattern:

```lua
params:add{
    type = 'control',
    id = 'sampler_' .. slot .. '_<key>',
    name = 'sampler ' .. slot .. ' <human-readable>',
    controlspec = controlspec.new(min, max, warp, step, default, unit),
    action = function(v) engine.sampler_set_param(slot, '<sc_key>', v) end,
}
```

Differences across the six:
- **amp**: 0-2 linear, default 0.5. Range > 1 because amp is post-fader and combined with send levels — some headroom is useful for loud sources.
- **amp_slew**: 0-5 sec linear, default 0.05. Slew time for amp transitions. Default is short enough to suppress clicks; longer values produce intentional volume swells.
- **cutoff**: 20-18000 Hz **exponential** warp. Exponential because pitch perception is logarithmic; linear cutoff would feel uneven on the encoder.
- **resonance**: 0-4 linear, default 1.
- **pan**: -1 to 1 linear, default 0 (center).
- **pan_slew**: 0-5 sec linear, default 1.

Every action calls `engine.sampler_set_param(slot, 'sc_param_key', value)` — forwarding the value to the SC kernel.

`★ Insight ─────────────────────────────────────`
**The `controlspec.new(min, max, warp, step, default, unit)` is the canonical way to define a continuous param**. The `warp` argument controls how the encoder's linear motion maps to the parameter value: `'lin'` is linear, `'exp'` is exponential. Always use `'exp'` for frequencies, cutoffs, and other perceptually-logarithmic values; use `'lin'` for amps, pans, and other perceptually-linear values.

**The `step` argument** controls the smallest increment. Smaller step = finer resolution but more encoder ticks needed to traverse the range. For amp (0-2 range), step 0.01 gives 200 ticks to traverse — about right. For cutoff (20-18000 Hz range), step 1 (1 Hz) is fine because the exp warp handles the perceptual mapping.

**The `unit` argument** is a display suffix in the params menu — empty for unitless params, 's' for seconds, 'Hz' for frequencies. Just cosmetic.
`─────────────────────────────────────────────────`

### Polyphony

```lua
    params:add{
        type = 'number',
        id = 'sampler_' .. slot .. '_polyphony',
        name = 'sampler ' .. slot .. ' polyphony',
        min = 1, max = 8, default = 1,
        action = function(v)
            local trigger_col, trigger_row
            if slot <= 8 then
                trigger_col = (slot * 2) - 1
                trigger_row = 4
            else
                trigger_col = ((slot - 8) * 2) - 1
                trigger_row = 6
            end
            local cell_id = string.format("%d_%d", trigger_col, trigger_row)
            Roles.polyphony[cell_id] = v
        end,
    }
```

**Lines 79-99**: polyphony param. Integer 1-8, default 1. The action computes the trigger cell's (col, row), formats the cell_id string, and writes to `Roles.polyphony[cell_id]`. This is read by `next_voice_key` in `cell_roles.lua` to know how many voice slots to round-robin through. Because `include_once` shares one `Roles` table, the write reaches the dispatcher directly.

### Send levels

```lua
    params:add{
        type = 'control', id = 'sampler_' .. slot .. '_dry_send',
        name = 'sampler ' .. slot .. ' dry send',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 1, ''),
        action = function(v) engine.sampler_set_param(slot, 'dry_send', v) end,
    }
    params:add{
        type = 'control', id = 'sampler_' .. slot .. '_reverb_send',
        name = 'sampler ' .. slot .. ' reverb send',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 0, ''),
        action = function(v) engine.sampler_set_param(slot, 'reverb_send', v) end,
    }
    params:add{
        type = 'control', id = 'sampler_' .. slot .. '_delay_send',
        name = 'sampler ' .. slot .. ' delay send',
        controlspec = controlspec.new(0, 2, 'lin', 0.01, 0, ''),
        action = function(v) engine.sampler_set_param(slot, 'delay_send', v) end,
    }
    params:add{
        type = 'control', id = 'sampler_' .. slot .. '_granular_send',
        name = 'sampler ' .. slot .. ' granular send',
        controlspec = controlspec.new(0, 1, 'lin', 0.01, 0, ''),
        action = function(v) engine.sampler_set_param(slot, 'granular_send', v) end,
    }
```

**Lines 100-123**: four send levels — dry, reverb, delay, granular. Same pattern: 0-2 range (except granular at 0-1), 0.01 step, all default 0 except dry (default 1 — the natural starting state).

The four sends correspond to the four FX buses in `Lied.sc`. Setting `reverb_send` to a non-zero value routes the sampler's signal into the reverb chain; same for the other sends.

### Randomize trigger

```lua
    params:add{
        type = 'trigger',
        id = 'sampler_' .. slot .. '_randomize',
        name = 'sampler ' .. slot .. ' randomize',
        action = function() VoiceParams.randomize_sampler(slot) end,
    }
end
```

**Lines 124-130**: a trigger param. Type `'trigger'` is a param that's not a value at all — it's a button. The action fires when the user "presses" it (selects + presses K3 in the params menu, or MIDI-triggers it).

## Randomize helper for samplers

```lua
function VoiceParams.randomize_sampler(slot)
    params:set('sampler_' .. slot .. '_amp',        math.random(20, 80) / 100)
    params:set('sampler_' .. slot .. '_cutoff',     math.random(500, 12000))
    params:set('sampler_' .. slot .. '_resonance',  math.random(50, 300) / 100)
    params:set('sampler_' .. slot .. '_pan',        (math.random() * 2) - 1)
end
```

**Lines 133-138**: set the four most-musical params to random values. Each `params:set` fires the corresponding action, which propagates to SC.

The choice of which params to randomize is editorial: amp, cutoff, resonance, pan are the ones most likely to produce interesting variation. The send levels and slews are deliberately NOT randomized — those are more "set-and-forget" params where the user typically wants a specific routing they configured.

`math.random(20, 80) / 100` gives a float in [0.20, 0.80] (not [0.0, 1.0]) — bounded amp to avoid silence-or-clipping extremes.

## The one-shot block (`add_oneshot_block`) — same pattern, smaller surface

Structurally parallel to `add_sampler_block` but with these differences:

- **No trigger_col/row math**: one-shots live at row 8 col `slot` (slot 1..12 = col 1..12).
- **State action** is simpler:
  ```lua
  action = function(idx)
      _G.GlobalSequencer.Toggled[slot][8] = (idx == 2)
      grid_dirty = true
  end,
  ```
- **No amp_slew range / cutoff range / etc. differences from sampler** — almost identical controlspecs.
- **Polyphony action** uses cell_id `"slot_8"`.

```lua
function VoiceParams.add_oneshot_block(slot)
    params:add{
        type = 'option',
        id = 'oneshot_' .. slot .. '_state',
        name = 'one-shot ' .. slot .. ' state',
        options = { 'off', 'on' },
        default = 1,
        action = function(idx)
            _G.GlobalSequencer.Toggled[slot][8] = (idx == 2)
            grid_dirty = true
        end,
    }
    -- ... [amp, amp_slew, cutoff, resonance, pan, pan_slew, polyphony, dry/reverb/delay/granular sends, randomize] ...
end
```

**Lines 144-238**: walks the same shape as sampler. We're skipping the per-param annotation because they're identical to sampler.

The only meaningful difference: the polyphony action uses `string.format("%d_%d", slot, 8)` directly because one-shots already use the slot number as the column.

`★ Insight ─────────────────────────────────────`
**Why are these two functions nearly-identical instead of being one abstract function?** Because the small differences (cell_id math, default amp value, granular_send max range — sampler can route 0-1 granular send, one-shot also 0-1) compound into enough code-path divergence that the abstraction would have flag arguments and conditional branches. Keeping them as parallel duplicate functions is easier to read and easier to modify per-class.

**Adding a new one-shot param** is just an `add_oneshot_block` edit. Adding the same param to samplers means duplicating into `add_sampler_block`. The duplication is intentional — the alternative would be more complex.
`─────────────────────────────────────────────────`

## One-shot source, folders and loading

Each one-shot slot has two extra param helpers covering where its audio comes from and how hits are chosen and accented. `add_oneshot_source_param(slot)` adds just the `source` option and is called **first** in the slot (before the `file` param in `schicksalslied.lua`); `add_oneshot_folder_and_accent_params(slot)` is called after the `file` param and adds the rest:

```lua
    params:add{
        type = 'option',
        id = p .. 'source',
        name = 'one-shot ' .. slot .. ' source',
        options = { 'file', 'folder' },
        default = 1,
        action = function(idx)
            VoiceParams._update_oneshot_visibility(slot)
            VoiceParams.load_selected_oneshot(slot)
        end,
    }

    -- Pick any file inside the folder you want; the whole folder loads.
    params:add{
        type = 'file',
        id = p .. 'folder',
        name = 'one-shot ' .. slot .. ' folder',
        action = function(_)
            if params:get(p .. 'source') == 2 then
                VoiceParams.load_selected_oneshot(slot)
            end
        end,
    }
```

**Why `source` goes first.** Two things depend on the order:

- **Menu cursor.** Switching `source` to `folder` hides `file` and shows `folder`. With `source` second, hiding `file` moved `source` up a row and the cursor ended up on `folder`, which looked like the first two params swapping places. With `source` first, its row never moves.
- **PSET read order.** PSET recall restores params in menu order, so `source` is applied before `file` and `folder`; only the selected side then loads, instead of both loading and the last one winning.

Besides `source` and `folder`, the second helper adds `sample_select` (`seq` / `random` / `lied`), `accent_mode` (`off` / `pattern` / `lied`), `accent_length` (1-8), eight `accent_step_N` toggles, `accent_boost` (default 1.6x) and `accent_unaccent` (default 0.7x). `_update_oneshot_visibility` shows only the params relevant to the chosen source and accent mode (the accent steps shown track `accent_length`).

**`source` is authoritative.** The slot has both a `file` param (defined in `schicksalslied.lua`, chapter 19) and a `folder` param, but only the one `source` selects ever reaches the engine:

- Changing `source` loads the newly selected one right away (`load_selected_oneshot`).
- The `folder` action only loads when `source == 2`; the `file` action (chapter 19) returns early unless `source == 1`.
- The `folder` param deliberately has **no `path =`**. A norns `file` param treats `path` as its initial *value*, not just the browser's start directory, so giving it one made `params:bang()` at boot "load" that directory into all twelve slots. Without it the param starts at `'-'` like the other file params.

To load a folder, the user picks **any file inside it** with the file browser; `load_selected_oneshot` takes the directory part of the picked path (`picked:match('(.*/)')`) and calls `load_oneshot_folder`.

```lua
function VoiceParams.claim_oneshot_source(slot, kind, key, count)
    local cur = Roles.oneshot_sources[slot]
    if cur and cur.kind == kind and cur.key == key then return false end
    Roles.oneshot_sources[slot] = { kind = kind, key = key, count = count }
    return true
end

function VoiceParams.clear_oneshot(slot)
    -- Every load claims the slot first, so no claim means SC holds nothing
    -- (and has nothing in flight): skip the redundant clear at boot/bang.
    if Roles.oneshot_sources[slot] == nil then return end
    Roles.oneshot_sources[slot] = nil
    engine.oneshot_clear(slot)
end
```

`Roles.oneshot_sources[slot] = { kind, key, count }` records what SC holds for each slot (`kind` is `'file'` or `'folder'`, `key` the path or directory, `count` the number of samples). It lives on the shared `Roles` table, which the dispatcher in chapter 12 reads. `claim_oneshot_source` **dedupes**: it returns false when the slot already holds that same file or directory, so repeat bangs (`params:bang()`, PSET recall, E3 stepping over files of one folder) don't reload it. `clear_oneshot` returns early when `oneshot_sources[slot]` is nil. Every load claims the slot first, so no claim means SC holds nothing (and has nothing in flight), and the clear would be redundant. This removes the pointless `oneshot_clear` calls at boot and on `params:bang()`. Otherwise it forgets the record and sends `engine.oneshot_clear`.

```lua
local AUDIO_EXTS = { wav = true, aif = true, aiff = true, flac = true }
local FOLDER_MAX_FILES = 128
local FOLDER_MAX_SEC = 600
local FOLDER_MAX_LIST_BYTES = 16000

function VoiceParams.load_oneshot_folder(slot, dir)
    -- ... empty dir -> clear; same dir already loaded -> return ...
    local names = {}
    for _, fname in ipairs(util.scandir(dir) or {}) do
        local ext = fname:match('%.([^./]+)$')
        if ext and AUDIO_EXTS[ext:lower()] then table.insert(names, fname) end
    end
    table.sort(names)
    -- ... walk names: audio.file_info readability, 600 s total, 128 files, 16000-byte list ...
    VoiceParams.claim_oneshot_source(slot, 'folder', dir, #files)
    engine.oneshot_load_files(slot, table.concat(files, '\n'))
    VoiceParams.reapply_oneshot(slot)
end
```

**Lua is the source of truth for a folder's contents.** `load_oneshot_folder` scans the directory (`util.scandir`), keeps files with an audio extension, **sorts** them, and drops anything unreadable (`audio.file_info` returns nothing) or over budget: at most **128 files**, at most **600 seconds of audio in total** (the same cap as one max-length sample, so a folder can't use more RAM than a single file could), and at most 16,000 bytes of path list (the list travels as one OSC string). It then records the source and sends SC the exact list as one **newline-separated string** with `engine.oneshot_load_files(slot, ...)`. Because Lua built the list, the `count` the dispatcher uses for `sample select` matches the number of buffers SC loaded, and file order matches buffer order. An empty folder clears the slot instead of loading.

## Randomize helpers for one-shots and granular

```lua
function VoiceParams.randomize_oneshot(slot)
    params:set('oneshot_' .. slot .. '_amp',       math.random(20, 80) / 100)
    params:set('oneshot_' .. slot .. '_cutoff',    math.random(500, 12000))
    params:set('oneshot_' .. slot .. '_resonance', math.random(50, 300) / 100)
    params:set('oneshot_' .. slot .. '_pan',       (math.random() * 2) - 1)
end

function VoiceParams.randomize_granular()
    Grain.randomize_all_rates()
end
```

**Lines 473-483**: same shape as `randomize_sampler`. The granular randomize delegates to `Grain.randomize_all_rates()` (defined in `grid_grain_params.lua`).

## The big one: `add_row2_cell_block` — role-aware per-cell params

The largest function in the file. Declares 50+ params per row-2 cell, covering:

1. Role selector (option).
2. State toggle (option).
3. Cell string (delegates to `add_cell_string_block`).
4. Seq mode block (delegates to `add_cell_seq_mode_block`, 15 params).
5. Shared params (amp, amp_slew, pan, pan_slew, polyphony, 4 sends, pitch_offset, hz_offset).
6. TriSin params (16: fm ratios, fm index/iscale, envelopes, cutoff, etc.). The volume-envelope params and `freq_slew` are also honored by the Sine role.
7. Ringer-only param (decay).
8. MIDI-only param (midi_channel).
9. Randomize trigger.

### Role selector

```lua
local ROLE_NAMES = {
    'Sine', 'TriSin', 'Ringer', 'crow 1+2', 'crow 3+4',
    'JF', 'JF run', 'JF quantize',
    'w/syn', 'w/del', 'w/tape looper', 'MIDI',
}

function VoiceParams.add_row2_cell_block(x)
    local cell_id = string.format("%d_2", x)
    local cs = controlspec

    params:add{
        type = 'option',
        id = 'cell_' .. x .. '_2_role',
        name = 'cell ' .. x .. ' role',
        options = ROLE_NAMES,
        default = VoiceParams._default_role_index(x),
        action = function(role_idx)
            local role = ROLE_NAMES[role_idx]
            local prev_role = Roles.cell_role[x]
            Roles.cell_role[x] = role
            local prev_alloc = Roles.allocated[cell_id]
            if prev_alloc and prev_alloc ~= role then
                if prev_alloc == 'TriSin' then
                    engine.trisin_free(cell_id)
                elseif prev_alloc == 'Ringer' then
                    engine.ringer_free(cell_id)
                elseif prev_alloc == 'Sine' then
                    engine.sine_free(cell_id)
                end
                Roles.allocated[cell_id] = nil
            end
            VoiceParams._update_row2_visibility(x, role)
            -- The new role's SC voice starts at SynthDef defaults; push this
            -- cell's current values (SC caches them until the voice allocates).
            if role ~= prev_role then VoiceParams.reapply_row2_cell(x) end
        end,
    }
```

**Lines 503-529**: the role param. `ROLE_NAMES` is the canonical list mirroring `Roles.ENUM` (chapter 12). Sine is first, which is also the default for every cell.

The action does four things:
1. **Update `Roles.cell_role[x]`** with the new role string.
2. **Free any previously-allocated SC voice** for this cell, if the previous role was Sine/TriSin/Ringer AND the new role differs.
3. **Update param visibility** to show role-relevant params and hide irrelevant ones.
4. **Re-push this cell's values to the new role's voice** with `reapply_row2_cell(x)`, but only when the role actually changed (`prev_role ~= role`). A fresh voice is created with SynthDef defaults, and the cell's `*_set_param` actions route by role, so without this step the params the user had already dialed in (amp, sends, hz offset, ...) would never reach the new voice. See the re-firing section below.

The "free previous" step matters: if cell 5 was TriSin (alloc'd a TriSin instance) and the user changes role to crow 1+2 (no SC instance needed), we should free the now-unused TriSin instance to avoid keeping dead SC voice nodes around.

### State toggle

```lua
    params:add{
        type = 'option',
        id = 'cell_' .. x .. '_2_state',
        name = 'cell ' .. x .. ' state',
        options = { 'off', 'on' },
        default = 1,
        action = function(idx)
            local on = (idx == 2)
            _G.GlobalSequencer.Toggled[x][2] = on
            if on then Roles.ensure_allocated(x, 2) end
            grid_dirty = true
        end,
    }
```

**Lines 533-545**: same shape as sampler state. The difference: when turning on, also call `Roles.ensure_allocated(x, 2)` — this guarantees the SC voice is allocated before the first fire. (Without this, the first fire's `ensure_allocated` inside the dispatcher would be called from the clock coroutine; pre-allocating is a tiny optimization that also lets us see "voice allocated" messages immediately on toggle.)

### Cell string + seq mode delegations

```lua
    VoiceParams.add_cell_string_block(x, 2)
    VoiceParams.add_cell_seq_mode_block(x, 2)
```

**Lines 547-551**: delegates to other functions (covered later in this walkthrough).

### Shared params

```lua
    params:add{
        type = 'control',
        id = 'cell_' .. x .. '_2_amp',
        name = 'cell ' .. x .. ' amp',
        controlspec = cs.new(0, 2, 'lin', 0.01, 0.5, ''),
        action = function(v) VoiceParams._set_cell_param(x, 'amp', v) end,
    }
    -- ... [amp_slew, pan, pan_slew] ...
    params:add{
        type = 'number',
        id = 'cell_' .. x .. '_2_polyphony',
        name = 'cell ' .. x .. ' polyphony',
        min = 1, max = 8, default = 4,
        action = function(v)
            Roles.polyphony[cell_id] = v
        end,
    }
    -- ... [4 send levels: dry, reverb, delay, granular] ...
```

**Lines 554-618**: shared params (amp, amp_slew, pan, pan_slew, polyphony, 4 sends; plus `hz_offset` after the pitch offset). The action of each amp/pan/pan_slew/sends call dispatches via `VoiceParams._set_cell_param(x, key, v)`, which routes to the active role's setParam (defined below). Polyphony writes directly to `Roles.polyphony`.

### Pitch offset

```lua
    params:add{
        type = 'number',
        id = 'cell_' .. x .. '_2_pitch_offset',
        name = 'cell ' .. x .. ' pitch offset',
        min = -36, max = 36, default = 0,
        formatter = function(param)
            local v = param:get()
            local suffix = ''
            if v == 0 then suffix = ' (unison)'
            elseif v % 12 == 0 then suffix = string.format(' (%+d oct)', v / 12)
            elseif math.abs(v) == 7 then suffix = v > 0 and ' (+P5)' or ' (-P5)'
            elseif math.abs(v) == 5 then suffix = v > 0 and ' (+P4)' or ' (-P4)'
            end
            return string.format('%+d st%s', v, suffix)
        end,
    }
```

**Lines 621-636**: pitch offset in semitones, -36 to +36 (three octaves up/down). The `formatter` function is Norns's hook for customizing how the value displays in the params menu. The formatter:

- Always shows `'+N st'` or `'-N st'` (signed semitones).
- Adds a parenthetical hint for special intervals: unison, octave multiples, perfect 5ths, perfect 4ths.

So the user sees `'+12 st (+1 oct)'` or `'-7 st (-P5)'` instead of just a number. This is a nice UX touch that doesn't change the underlying value but makes navigation more musical.

`★ Insight ─────────────────────────────────────`
**The `formatter` hook is widely underused in Norns scripts.** Many scripts show raw numbers where a formatted string would be more useful. Examples where formatting helps: percentages (display 0.7 as "70%"), beats (display 0.5 as "1/2 beat"), MIDI note numbers (display 60 as "C4"), curve values (display 4 as "exp"). The formatter doesn't affect the stored value; it only changes the display. Cheap UX win.

**The formatter receives the param itself**, not the value. `param:get()` reads the current value. This is because the formatter might want to consult other state on the param (like the option list for an option-type param). For most cases, `param:get()` is what you want.
`─────────────────────────────────────────────────`

### TriSin-only params

```lua
    params:add{
        type = 'control',
        id = 'cell_' .. x .. '_2_fm_carrier_ratio',
        name = 'cell ' .. x .. ' fm carrier ratio',
        controlspec = cs.new(0.1, 16, 'lin', 0.01, 1, ''),
        action = function(v) VoiceParams._set_trisin_only(x, 'cRatio', v) end,
    }
    -- ... [fm_modulator_ratio, fm_index, fm_iscale,
    --      attack, release, attack_curve, release_curve,
    --      fm_env_attack, fm_env_release, fm_env_attack_curve, fm_env_release_curve,
    --      cutoff, cutoff_env, resonance, freq_slew] ...
```

**Lines 648-759**: 16 TriSin-specific params (the envelope and `freq_slew` ones are also routed to Sine voices by `_set_trisin_only`). Each action calls `VoiceParams._set_trisin_only(x, sc_key, v)`, which writes to SC ONLY IF the cell's current role is TriSin (the function checks; we'll see it below). This makes the params safe to define for all cells — even if the cell is currently set to Ringer, writes here are silently dropped.

The param names map to TriSin SynthDef args:
- `fm_carrier_ratio` → SC arg `cRatio`
- `fm_modulator_ratio` → `mRatio`
- `fm_index` → `index`
- `fm_iscale` → `iScale`
- `attack` → `attack` (volume envelope)
- `release` → `release`
- `attack_curve`, `release_curve` → `cAtk`, `cRel`
- `fm_env_attack`, `fm_env_release` → `iattack`, `irelease` (FM index envelope)
- `fm_env_attack_curve`, `fm_env_release_curve` → `ciAtk`, `ciRel`
- `cutoff`, `cutoff_env`, `resonance` → cutoff filter params
- `freq_slew` → glide time

### Ringer-only param

```lua
    params:add{
        type = 'control',
        id = 'cell_' .. x .. '_2_decay',
        name = 'cell ' .. x .. ' decay',
        controlspec = cs.new(0.1, 20, 'lin', 0.01, 3, ''),
        action = function(v) VoiceParams._set_ringer_only(x, 'index', v) end,
    }
```

**Lines 762-768**: a single Ringer-specific param. The `decay` param maps to Ringer's `index` SynthDef arg (which controls envelope release time via the formula `releaseTime: index.abs * 2` in `Ringer.sc`).

### MIDI-only param

```lua
    params:add{
        type = 'number',
        id = 'cell_' .. x .. '_2_midi_channel',
        name = 'cell ' .. x .. ' midi channel',
        min = 0, max = 16, default = 0,  -- 0 = 'midi default channel'
        formatter = function(p)
            return p:get() == 0 and 'default' or tostring(p:get())
        end,
        action = function(_)
            Midi.on_channel_change(x, 2)
        end,
    }
```

**Lines 771-782**: MIDI channel param, 0-16. 0 is the default and means "use the `midi default channel` param" (`Midi.dispatch` makes that substitution); the `formatter` shows it as `default`. The action calls `Midi.on_channel_change(x, 2)` — a hook that lets the MIDI role respond to channel changes: it sends a note-off for the cell's sounding note on its old channel, so the note isn't stranded.

### Per-cell randomize trigger

```lua
    params:add{
        type = 'trigger',
        id = 'cell_' .. x .. '_2_randomize',
        name = 'cell ' .. x .. ' randomize',
        action = function() VoiceParams.randomize_row2_cell(x) end,
    }
end
```

**Lines 785-790**: the randomize trigger. Delegates to `randomize_row2_cell` (covered below).

## Per-role helpers: routing param writes to the right SC method

```lua
function VoiceParams._default_role_index(x)
    local role_name = Roles.ROW_2_DEFAULTS[x] or 'Sine'
    for i, name in ipairs(ROLE_NAMES) do
        if name == role_name then return i end
    end
    return 1  -- Sine
end
```

**Lines 794-800**: convert a column's default role name (from `Roles.ROW_2_DEFAULTS[x]`) to its index in `ROLE_NAMES`. Used by the role param's `default` field.

The lookup is O(N) but N is small (12 roles) and this only runs at init.

```lua
function VoiceParams._set_cell_param(x, param_key, val)
    local cell_id = string.format("%d_2", x)
    local role = ROLE_NAMES[params:get('cell_' .. x .. '_2_role')]
    if role == 'TriSin' then
        engine.trisin_set_param(cell_id, param_key, val)
    elseif role == 'Ringer' then
        engine.ringer_set_param(cell_id, param_key, val)
    elseif role == 'Sine' then
        engine.sine_set_param(cell_id, param_key, val)
    end
end

function VoiceParams._set_trisin_only(x, param_key, val)
    local cell_id = string.format("%d_2", x)
    local role = ROLE_NAMES[params:get('cell_' .. x .. '_2_role')]
    if role == 'TriSin' then
        engine.trisin_set_param(cell_id, param_key, val)
    elseif role == 'Sine' then
        engine.sine_set_param(cell_id, param_key, val)
    end
end

function VoiceParams._set_ringer_only(x, param_key, val)
    local cell_id = string.format("%d_2", x)
    local role = ROLE_NAMES[params:get('cell_' .. x .. '_2_role')]
    if role == 'Ringer' then
        engine.ringer_set_param(cell_id, param_key, val)
    end
end
```

**Lines 804-832**: three role-routing helpers.

- **`_set_cell_param`**: dispatches to the Sine, TriSin or Ringer voice based on current role. Used for shared params (amp, pan, hz_offset, etc.) that all three classes have.
- **`_set_trisin_only`**: writes if the current role is TriSin, or Sine (Sine shares TriSin's volume envelope and `freq_slew` arguments; FM-only keys sent to a Sine voice are simply ignored by its SynthDef). Used for TriSin-style params.
- **`_set_ringer_only`**: writes only if current role is Ringer. Used for Ringer-specific params.

Crow/JF/w/* roles have no SC voice — the role check filters out writes for those roles entirely. Setting a TriSin-only param while a cell is in crow mode is a no-op (silently).

`★ Insight ─────────────────────────────────────`
**Why three helpers instead of one with a class-filter arg?** Because each helper is called from many param actions, and the param actions are easier to read when the routing is explicit (`_set_trisin_only(x, 'cRatio', v)` is obvious; `_set_role_param(x, 'cRatio', 'TriSin', v)` is less so). The duplication is intentional.

**A subtle thing**: changes to a TriSin-only param while the cell is in Ringer mode are still **stored in the param** (params:get/set work normally), they just don't propagate to SC. When the user changes back to TriSin, the role action calls `reapply_row2_cell(x)` (see the re-firing section below), which re-fires every SC-bound param so the stored values reach the new voice. The state action's `Roles.ensure_allocated` call is a separate step: it allocates the voice immediately, so subsequent param changes can propagate.
`─────────────────────────────────────────────────`

## Dynamic visibility by role (`_update_row2_visibility`)

```lua
function VoiceParams._update_row2_visibility(x, role)
    local trisin_only = {
        'fm_carrier_ratio', 'fm_modulator_ratio', 'fm_index', 'fm_iscale',
        'fm_env_attack', 'fm_env_release', 'fm_env_attack_curve', 'fm_env_release_curve',
        'cutoff', 'cutoff_env', 'resonance',
    }
    local envelope_and_slew = {
        'attack', 'release', 'attack_curve', 'release_curve', 'freq_slew',
    }
    local ringer_only = { 'decay' }
    local midi_only = { 'midi_channel' }
    local shared = { 'amp', 'amp_slew', 'pan', 'pan_slew', 'polyphony',
                     'dry_send', 'reverb_send', 'delay_send', 'granular_send', 'hz_offset' }

    local prefix = 'cell_' .. x .. '_2_'
    local function show_or_hide(list, show)
        for _, p in ipairs(list) do
            if show then
                params:show(prefix .. p)
            else
                params:hide(prefix .. p)
            end
        end
    end

    -- Shared params apply to all SC voices (TriSin / Ringer / Sine)
    show_or_hide(shared, role == 'TriSin' or role == 'Ringer' or role == 'Sine')
    show_or_hide(envelope_and_slew, role == 'TriSin' or role == 'Sine')
    show_or_hide(trisin_only, role == 'TriSin')
    show_or_hide(ringer_only, role == 'Ringer')
    show_or_hide(midi_only, role == 'MIDI')

    local pitch_offset_visible = (role ~= 'w/tape looper')
    if pitch_offset_visible then
        params:show(prefix .. 'pitch_offset')
    else
        params:hide(prefix .. 'pitch_offset')
    end

    _menu.rebuild_params()
end
```

**Lines 835-880**: dynamic visibility for row-2 params based on the current role.

Five lists of params:
- `trisin_only` (11 params): FM, FM envelope, and filter params, TriSin-specific.
- `envelope_and_slew` (5 params): volume attack/release (+ curves) and `freq_slew`, shared by TriSin and Sine.
- `ringer_only` (1 param): Ringer-specific.
- `midi_only` (1 param): MIDI-specific.
- `shared` (10 params): all three SC voices (amp, amp_slew, pan, pan_slew, polyphony, 4 sends, hz_offset).

The visibility logic:
- Shared params visible iff role is Sine, TriSin or Ringer (the only roles with SC voices).
- Envelope/slew params iff role is TriSin or Sine.
- TriSin-only iff role is TriSin.
- Ringer-only iff role is Ringer.
- MIDI-only iff role is MIDI.
- Pitch offset visible for all roles EXCEPT w/tape looper (w/tape doesn't use pitch).

`_menu.rebuild_params()` triggers the params menu to recalculate its display.

## Per-cell randomize (`randomize_row2_cell`)

```lua
function VoiceParams.randomize_row2_cell(x)
    local role = ROLE_NAMES[params:get('cell_' .. x .. '_2_role')]
    local prefix = 'cell_' .. x .. '_2_'
    params:set(prefix .. 'amp', math.random(20, 80) / 100)
    params:set(prefix .. 'pan', (math.random() * 2) - 1)
    if role == 'TriSin' then
        params:set(prefix .. 'fm_index', math.random(0, 10))
        params:set(prefix .. 'cutoff', math.random(500, 12000))
        params:set(prefix .. 'resonance', math.random(50, 350) / 100)
    elseif role == 'Ringer' then
        params:set(prefix .. 'decay', math.random(50, 1500) / 100)
    elseif role == 'Sine' then
        params:set(prefix .. 'attack', math.random(1, 100) / 100)
        params:set(prefix .. 'release', math.random(10, 200) / 100)
    end
end
```

**Lines 883-898**: role-aware randomize. Always randomizes amp + pan. If role is TriSin, also randomizes FM index, cutoff, resonance. If Ringer, randomizes decay. If Sine, randomizes the attack and release times.

This is more useful than blindly randomizing every param because cell parameters that don't apply to the current role wouldn't audibly change anything.

## The seq-mode block: 15 params per cell + defaults

The seq_mode block has 15 params per cell:
- 1 mode (option-type with 4 options)
- 1 scale (continuous, for lied mode)
- 1 fixed_value (option-type, for fixed mode)
- 1 num_steps (integer, for user_seq mode)
- 8 step_N_duration (option-type, for user_seq mode)
- 2 random_min/max (option-type, for random mode)
- 1 phase (continuous, applies to all modes)

```lua
local SEQ_MODE_OPTIONS = { 'lied', 'fixed', 'seq', 'random' }

function VoiceParams.add_cell_seq_mode_block(x, y)
    local prefix = 'cell_' .. x .. '_' .. y .. '_seq_'

    params:add{
        type = 'option',
        id = prefix .. 'mode',
        name = string.format('cell %d-%d seq mode', x, y),
        options = SEQ_MODE_OPTIONS,
        default = VoiceParams._default_seq_mode_index(x, y),
        action = function(idx)
            VoiceParams._update_seq_mode_visibility(x, y, idx)
        end,
    }
```

**Lines 903-917**: the mode param. Action: trigger visibility refresh.

```lua
    params:add{
        type = 'control',
        id = prefix .. 'scale',
        name = 'rate scale',
        controlspec = controlspec.new(0.0625, 64, 'lin', 0.0625,
            VoiceParams._default_seq_scale(x, y), ''),
    }
```

**Lines 918-926**: scale for lied mode. Range 0.0625 (1/16) to 64. Step 0.0625 — so every encoder tick lands on a 1/16-beat multiple. Default is per-cell (8 for "lied row" cells, 1 otherwise).

The comment in the source notes: "step + min on the same 1/16-beat grid so integer values (1, 2, 4, 8, ...) are always exact multiples and reachable via encoder." This is a careful controlspec choice — without aligned step and min, the user could end up at 1.0625 (not a musical multiple) when scrolling.

```lua
    params:add{
        type = 'option',
        id = prefix .. 'fixed_value',
        name = 'fixed value',
        options = Timing.labels(),
        default = Timing.idx_for_value(VoiceParams._default_fixed_value(x, y)),
    }
```

**Lines 931-937**: fixed_value option. Options come from `Timing.labels()` (28 musical fractions: 1/64, 1/32, ..., 32, 64). Default is the index closest to the per-cell default (computed by `_default_fixed_value`).

```lua
    params:add{
        type = 'number',
        id = prefix .. 'num_steps',
        name = 'num steps',
        min = 1, max = 8, default = 4,
        action = function(n)
            if params:get(prefix .. 'mode') == 3 then
                for s = 1, 8 do
                    local pid = prefix .. 'step_' .. s .. '_duration'
                    if s <= n then params:show(pid) else params:hide(pid) end
                end
                _menu.rebuild_params()
            end
        end,
    }
```

**Lines 938-952**: num_steps param. The action shows/hides step params based on the new num_steps value — BUT only if currently in user_seq mode (mode 3). In other modes, num_steps changes are silently stored but don't affect visibility.

```lua
    for s = 1, 8 do
        params:add{
            type = 'option',
            id = prefix .. 'step_' .. s .. '_duration',
            name = 'step ' .. s .. ' duration',
            options = Timing.labels(),
            default = Timing.idx_for_value(1),
        }
    end
```

**Lines 953-961**: 8 step duration params. All default to "1 beat" (index 14 in Timing.OPTIONS).

```lua
    params:add{
        type = 'option',
        id = prefix .. 'random_min',
        name = 'random min',
        options = Timing.labels(),
        default = Timing.idx_for_value(1),
    }
    params:add{
        type = 'option',
        id = prefix .. 'random_max',
        name = 'random max',
        options = Timing.labels(),
        default = Timing.idx_for_value(16),
    }
```

**Lines 962-975**: random min/max bounds. Default min = 1 beat, max = 16 beats — a useful range for random-rate cells.

```lua
    params:add{
        type = 'control',
        id = prefix .. 'phase',
        name = 'phase offset',
        controlspec = controlspec.new(0, 16, 'lin', 0.0625, 0, 'beats'),
    }
end
```

**Lines 980-986**: the phase param. Range 0-16 beats, 1/16-beat step. Applies in all modes, since `clock.sync` is shared by all rate computations. Use case: backbeat patterns where cell X fires on beat 0, 2, 4 (rate=2 phase=0) and cell Y fires on beat 1, 3, 5 (rate=2 phase=1).

### Default helpers

```lua
function VoiceParams._default_seq_mode_index(x, y)
    return 1
end

function VoiceParams._default_seq_scale(x, y)
    if y == 2 and x >= 3 and x <= 8 then return 8 end
    return 1
end

function VoiceParams._default_fixed_value(x, y)
    if y == 2 then
        if x == 1 or x == 2 then return 8
        elseif x == 13 then return 3
        elseif x == 14 then return 1.5
        elseif x == 15 then return 1
        elseif x == 16 then return 0.5
        end
    elseif y == 4 or y == 6 then return 2 end
    return 1
end
```

**Lines 994-1013**: three default helpers.

- `_default_seq_mode_index` always returns 1 (lied mode). The comment explains: "all cells default to lied (option index 1) regardless of cell. This loses the naherinlied-specific per-column starting rates but gives a consistent byte-driven starting behavior across the grid."
- `_default_seq_scale` returns 8 for row 2 cols 3-8 (the sequins-derived columns from naherinlied); 1 otherwise.
- `_default_fixed_value` returns the per-cell default rate (used as the starting point for fixed mode when the user switches to fixed).

## Seq-mode visibility

Briefly:

- mode 1 (lied) shows: `scale`.
- mode 2 (fixed) shows: `fixed_value`.
- mode 3 (user_seq) shows: `num_steps` + first N `step_N_duration` (where N = num_steps).
- mode 4 (random) shows: `random_min`, `random_max`.

`_menu.rebuild_params()` at the end refreshes the menu display.

## The value-mode block for samplers and one-shots

Value-mode block for samplers and one-shots. Takes a `value_kind` ('position', 'duration', or 'rate') and adds 13 params per kind.

```lua
local VALUE_MODE_OPTIONS = { 'lied', 'fixed', 'seq', 'random' }

function VoiceParams.add_cell_value_mode_block(x, y, value_kind, range_lo, range_hi)
    local prefix = 'cell_' .. x .. '_' .. y .. '_' .. value_kind .. '_'

    params:add{
        type = 'option',
        id = prefix .. 'mode',
        name = string.format('cell %d-%d %s mode', x, y, value_kind),
        options = VALUE_MODE_OPTIONS,
        default = 1,
        action = function(idx)
            VoiceParams._update_value_mode_visibility(x, y, value_kind, idx)
        end,
    }
```

**Lines 1051-1065**: mode param. Same shape as seq_mode but with `value_kind` in the prefix.

```lua
    local rate_mode = (value_kind == 'rate')
    local cs
    if not rate_mode then
        local step = (value_kind == 'position' or value_kind == 'duration') and 0.001
            or (range_hi - range_lo) / 1000
        cs = controlspec.new(range_lo, range_hi, 'lin', step,
            (range_lo + range_hi) / 2, '')
    end

    local function add_value_param(id, name, default_value)
        if rate_mode then
            params:add{
                type = 'option', id = id, name = name,
                options = Timing.rate_labels(),
                default = Timing.rate_idx_for_value(default_value),
            }
        else
            params:add{ type = 'control', id = id, name = name, controlspec = cs }
        end
    end
```

**Lines 1070-1089**: helper closure `add_value_param`. The structure branches on whether `value_kind == 'rate'`:

- **Rate kind**: use option-type param with `Timing.rate_labels()` (the signed-musical-fraction list).
- **Non-rate (position/duration)**: use control-type param with a continuous range.

The closure captures `cs` (the controlspec) — for non-rate, we build one controlspec at the top and reuse for every continuous param. For rate, the closure ignores the controlspec branch and builds an option param.

```lua
    add_value_param(prefix .. 'fixed_value', 'fixed value',
        rate_mode and 1 or ((range_lo + range_hi) / 2))
    params:add{
        type = 'number',
        id = prefix .. 'num_steps',
        name = 'num steps',
        min = 1, max = 8, default = 4,
        action = function(n)
            if params:get(prefix .. 'mode') == 3 then
                for s = 1, 8 do
                    local pid = prefix .. 'step_' .. s .. '_value'
                    if s <= n then params:show(pid) else params:hide(pid) end
                end
                _menu.rebuild_params()
            end
        end,
    }
    for s = 1, 8 do
        add_value_param(prefix .. 'step_' .. s .. '_value', 'step ' .. s .. ' value',
            rate_mode and 1 or ((range_lo + range_hi) / 2))
    end
    add_value_param(prefix .. 'random_min', 'random min',
        rate_mode and 0.5 or range_lo)
    add_value_param(prefix .. 'random_max', 'random max',
        rate_mode and 2 or range_hi)
end
```

**Lines 1091-1116**: the rest of the param block. Same structure as seq_mode: fixed_value, num_steps, 8 step values, random min/max. Each value uses `add_value_param` so the rate-vs-non-rate branching happens in one place.

The defaults are computed inline: rate mode defaults to 1 (native rate), 0.5 (half-speed for random min), 2 (double-speed for random max); non-rate defaults to the midpoint of the range.

## Re-firing param actions (`reapply_sampler` / `reapply_oneshot` / `reapply_row2_cell`)

```lua
local SC_BOUND_KEYS = {
    'amp', 'amp_slew', 'cutoff', 'resonance', 'pan', 'pan_slew',
    'dry_send', 'reverb_send', 'delay_send', 'granular_send',
}
local function rebang(prefix, keys)
    for _, key in ipairs(keys) do
        local pid = prefix .. key
        if params.lookup[pid] then params:lookup_param(pid):bang() end
    end
end
function VoiceParams.reapply_sampler(slot)
    rebang('sampler_' .. slot .. '_', SC_BOUND_KEYS)
end
function VoiceParams.reapply_oneshot(slot)
    rebang('oneshot_' .. slot .. '_', SC_BOUND_KEYS)
end

local ROW2_SC_KEYS = {
    'amp', 'amp_slew', 'pan', 'pan_slew', 'dry_send', 'reverb_send',
    'delay_send', 'granular_send', 'hz_offset',
    'fm_carrier_ratio', 'fm_modulator_ratio', 'fm_index', 'fm_iscale',
    'attack', 'release', 'attack_curve', 'release_curve',
    'fm_env_attack', 'fm_env_release', 'fm_env_attack_curve', 'fm_env_release_curve',
    'cutoff', 'cutoff_env', 'resonance', 'freq_slew', 'decay',
}
function VoiceParams.reapply_row2_cell(x)
    rebang('cell_' .. x .. '_2_', ROW2_SC_KEYS)
end
```

**Lines 1127-1156**: re-fire param actions so their `engine.*_set_param` calls push the current Lua values to a freshly-created SC instance. Three situations call them:

- **After a sampler or one-shot load**: `loadSampler`/`loadOneShot` create a fresh SC instance with SynthDef defaults. Without re-firing, the Lua-side values would silently diverge from SC. (For one-shots the kernel also carries the previous instance's live params across a reload; the re-fire covers the first load and any param that arrived mid-load.)
- **After a row-2 role change** (`reapply_row2_cell`, called from the role action only when the role actually changed): the new voice starts at defaults, and every row-2 SC-bound action routes by the cell's *current* role, so banging them all only reaches the active voice. `ROW2_SC_KEYS` lists every row-2 param whose action forwards to SC (shared, FM, envelope, filter and decay).
- **After a panic** (`reapply_row2_cell(x)` for all 16 cells): freeing the SC voices also drops their settings in SC, so panic sends each cell's current values again, and SC keeps them until the voice is allocated.

The trick is **`params:lookup_param(pid):bang()`**: `bang()` runs the param's action with its current value. The action's `engine.sampler_set_param(slot, key, v)` lands in SC's pending-params cache if the instance is still mid-fork allocation; the kernel applies pending params at the end of the alloc fork.

`★ Insight ─────────────────────────────────────`
**Use `:bang()`, not `params:set(pid, params:get(pid))`, to re-fire an action.** Setting a param to its own current value is a **no-op** in norns: `Control:set` only updates (and fires the action) when the clamped value differs from the stored one. An earlier version of these helpers used the set-to-self idiom, so the re-fire silently did nothing and a reloaded voice kept its SynthDef defaults. `params:lookup_param(id):bang()` always calls the action.

**Why iterate whitelists (`SC_BOUND_KEYS`, `ROW2_SC_KEYS`) instead of all params?** Because only some params' actions send an OSC command to SC. Sequencer-related params (state, polyphony, randomize trigger) are Lua-side only, so re-firing them wouldn't help.

**The `params.lookup[pid]` defensive check** skips ids that don't exist (for example sampler/one-shot params the whitelist names but a slot doesn't define). Skip silently.
`─────────────────────────────────────────────────`

## The cell string assignment surface (gridless operation)

The single biggest UX surface in `voice_params.lua`.

```lua
function VoiceParams.bind_sequencer(seq)
    seq.on_history_changed_fn = function()
        VoiceParams.refresh_all_cell_string_params()
    end
    seq.on_cell_assigned_fn = function(x, y)
        VoiceParams.refresh_one_cell_string_param(x, y)
    end
end
```

**Lines 1176-1183**: install hooks on the Sequencer module. Called from `schicksalslied.lua:init()` after the canonical Sequencer is created. The hooks are how voice_params reacts to history mutations and cell assignments.

```lua
local STRING_PARAM_TRUNCATE = 18

local function build_options_for_cell(custom_str)
    local opts = { '(none)' }
    if custom_str and custom_str ~= '' and custom_str ~= ' ' then
        opts[2] = '(grid: ' .. string.sub(custom_str, 1, STRING_PARAM_TRUNCATE) .. ')'
    else
        opts[2] = '(custom)'
    end
    local Seq = _G.GlobalSequencer
    if Seq and Seq.history then
        for i, s in ipairs(Seq.history) do
            opts[#opts + 1] = string.format('%d: %s', i, string.sub(s, 1, STRING_PARAM_TRUNCATE))
        end
    end
    return opts
end
```

**Lines 1185-1205**: build the option list for one cell's string param. Three categories:

- **Option 1: `'(none)'`** — always present, represents "cell is empty/silent."
- **Option 2: `'(custom)'` or `'(grid: <text>)'`** — the display-only state. If the cell has a non-history string assigned, show its content (truncated to 18 chars).
- **Options 3+**: each history entry as `'N: <text>'`.

Truncation to 18 chars is for menu display — longer strings would overflow Norns's screen.

```lua
function VoiceParams.add_cell_string_block(x, y)
    params:add{
        type = 'option',
        id = 'cell_' .. x .. '_' .. y .. '_string',
        name = string.format('cell %d-%d string', x, y),
        options = build_options_for_cell(nil),
        default = 1,
        action = function(idx)
            local Seq = _G.GlobalSequencer
            if Seq == nil then return end
            if idx == 1 then
                Seq.assign(x, y, ' ', true)
            elseif idx == 2 then
                -- no-op
            else
                local slot = idx - 2
                local s = Seq.history[slot]
                if s then Seq.assign(x, y, s, true) end
            end
        end,
    }
end
```

**Lines 1207-1229**: declare the cell string param.

The action branches on the selected option index:
- **idx 1**: assign empty string. The `true` is the `silent` flag — don't fire the on_cell_assigned hook (which would re-fire this action and loop).
- **idx 2**: no-op. Selecting `(custom)`/`(grid: ...)` is just a display state; manually selecting it doesn't change the cell.
- **idx 3+**: lookup history at `idx - 2`, assign that string.

```lua
local STRING_CELLS = (function()
    local t = {}
    for x = 1, 16 do t[#t + 1] = { x, 2 } end
    for y = 4, 6, 2 do
        for x = 1, 16 do t[#t + 1] = { x, y } end
    end
    for x = 1, 12 do t[#t + 1] = { x, 8 } end   -- row 8 cols 1-12
    return t
end)()
```

**Lines 1232-1240**: build the list of cells that have string params. Row 2 cols 1-16, row 4 cols 1-16, row 6 cols 1-16, row 8 cols 1-12. Total: 16 + 16 + 16 + 12 = 60 cells.

The immediately-invoked function pattern (IIFE) `(function() ... end)()` constructs the table at load time. After this, `STRING_CELLS` is a fixed array.

```lua
function VoiceParams.refresh_one_cell_string_param(x, y)
    local Seq = _G.GlobalSequencer
    if Seq == nil then return end
    local pid = 'cell_' .. x .. '_' .. y .. '_string'
    local p = params.lookup and params.lookup[pid] and params:lookup_param(pid)
    if not p then return end

    local stored = Seq._cell_assigned_strings[x .. '_' .. y]
    local slot
    if stored and stored ~= '' and stored ~= ' ' then
        for i, h in ipairs(Seq.history) do
            if h == stored then slot = i; break end
        end
    end

    local custom_str = (stored and not slot and stored ~= '' and stored ~= ' ') and stored or nil
    p.options = build_options_for_cell(custom_str)
    p.count = #p.options

    local opt_idx = (stored == nil or stored == '' or stored == ' ') and 1
        or (slot and (slot + 2) or 2)
    params:set(pid, opt_idx, true)
end
```

**Lines 1244-1266**: refresh one cell's string param. Logic:

1. Look up the param.
2. Read the cell's stored string from `_cell_assigned_strings`.
3. Try to find the string in history (sets `slot` if matched).
4. Compute `custom_str` for the display label: nil if matched OR if empty; the stored string otherwise.
5. Rebuild the option list with that `custom_str`.
6. Mutate `p.options` and `p.count` in place (Norns supports this).
7. Set the displayed value:
   - Empty / nil string → option 1 (`(none)`).
   - Matched history slot N → option N+2.
   - Custom string (not matched) → option 2 (`(grid: ...)`).

The `params:set(pid, opt_idx, true)` is silent — doesn't fire the action — to avoid the loop.

```lua
function VoiceParams.refresh_all_cell_string_params()
    for _, c in ipairs(STRING_CELLS) do
        VoiceParams.refresh_one_cell_string_param(c[1], c[2])
    end
    if _menu and _menu.rebuild_params then _menu.rebuild_params() end
end
```

**Lines 1270-1275**: refresh all 60 cells. Called when history changes (so option lists need updating across all cells). The single `_menu.rebuild_params()` at the end is more efficient than calling rebuild_params 60 times.

## State params for sampler rate cells

```lua
function VoiceParams.add_rate_cell_state_block(x, y)
    params:add{
        type = 'option',
        id = 'cell_' .. x .. '_' .. y .. '_state',
        name = string.format('cell %d-%d state', x, y),
        options = { 'off', 'on' },
        default = 1,
        action = function(idx)
            _G.GlobalSequencer.Toggled[x][y] = (idx == 2)
            grid_dirty = true
        end,
    }
end
```

**Lines 1282-1294**: declares a state param for sampler rate cells (rows 4/6 even cols). The shape mirrors the row-2 / sampler / one-shot state params, but with a per-cell ID using x/y directly.

Without this, rate cells would be the only toggle cells that don't have a state param — making MIDI mapping / gridless workflows incomplete. Adding this closes that gap.

## Value-mode visibility

```lua
function VoiceParams._update_value_mode_visibility(x, y, value_kind, mode_idx)
    local prefix = 'cell_' .. x .. '_' .. y .. '_' .. value_kind .. '_'
    local fixed_params = { 'fixed_value' }
    local random_params = { 'random_min', 'random_max' }

    local function show_or_hide(list, show)
        for _, p in ipairs(list) do
            if show then params:show(prefix .. p)
            else params:hide(prefix .. p) end
        end
    end
    show_or_hide(fixed_params, mode_idx == 2)
    show_or_hide(random_params, mode_idx == 4)

    if mode_idx == 3 then
        params:show(prefix .. 'num_steps')
        local n = params:get(prefix .. 'num_steps') or 4
        for s = 1, 8 do
            local pid = prefix .. 'step_' .. s .. '_value'
            if s <= n then params:show(pid) else params:hide(pid) end
        end
    else
        params:hide(prefix .. 'num_steps')
        for s = 1, 8 do params:hide(prefix .. 'step_' .. s .. '_value') end
    end
    _menu.rebuild_params()
end
```

**Lines 1296-1323**: same shape as `_update_seq_mode_visibility` but for value-mode sub-params. Notable differences:

- No `scale` param (lied mode just returns nil for the value, and the dispatcher computes from bytes).
- Step params use `step_N_value` (not `step_N_duration`).

## Module return

```lua
return VoiceParams
```

**Line 1325**: the module table return. `include_once 'lib/voice_params'` returns this table.

## Summary

`voice_params.lua` has heavy structural repetition: every voice cell, sampler, and one-shot has a parallel set of params with parallel action shapes. The patterns to internalize:

- **Block helper per "thing"**: `add_sampler_block(slot)`, `add_oneshot_block(slot)`, `add_row2_cell_block(x)`. Each adds a fixed number of params for one instance of the thing.
- **Per-param `params:add{...}` declarations** with action closures that capture the per-instance context (slot, cell coords).
- **`engine.<setter>(slot/cellId, key, v)`** in nearly every action — that's how Lua-side param changes propagate to SC.
- **`include_once` shares one table per module**: actions write shared state such as `Roles.polyphony` and `Roles.cell_role` straight through the local `Roles`. The one remaining `_G` hop is `_G.GlobalSequencer`, which the cell string and state actions use to reach the sequencer.
- **Dynamic visibility helpers** for option-typed mode params (`_update_seq_mode_visibility`, `_update_value_mode_visibility`, `_update_row2_visibility`).
- **`_menu.rebuild_params()` calls** at the end of every visibility-changing function — without these, the params menu wouldn't reflect the new state.
- **Defensive `or default` fallbacks** in actions that read other params: the actions might fire before all params are added (during init), and defaults keep them from crashing.

Reading the file top to bottom: the sampler block establishes the basic patterns; the one-shot block reinforces them; the row-2 block extends them with role-aware dispatch; the seq/value mode blocks add another layer of dynamic visibility; the cell string code adds the gridless-operation surface.
