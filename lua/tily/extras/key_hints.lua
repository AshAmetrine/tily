local M = { mode = "tily.extras.key_hints" }
local map = tily.keymap
local ui = tily.ui

-- Bindings can still be added after setup, until the first frame.
local hints
local function active_hints(mode)
    if not mode then return end
    if not hints then
        hints = {}
        for _, binding in ipairs(map.bindings()) do
            if binding.desc then
                local entries = hints[binding.mode] or { max_width = 0 }
                local key = binding.key:gsub("^<(F%d+)>$", "%1")
                local text = key .. " " .. binding.desc
                local width = ui.text_width(text)
                entries[#entries + 1] = { text = text, width = width }
                entries.max_width = math.max(entries.max_width, width)
                hints[binding.mode] = entries
            end
        end
    end
    return hints[mode.name]
end

local function row_layout(screen, state)
    if ui.builtin.login_box.layout(screen, state).bounds.y == 0 then return end
    return { bounds = { x = 0, y = 0, width = screen.width, height = 1 } }
end

local function draw_row(canvas, _, bounds)
    local entries = active_hints(map.get())
    if not entries then return end
    local x = 0
    for _, hint in ipairs(entries) do
        if x + hint.width <= bounds.width then
            canvas:text(x, 0, hint.text)
            x = x + hint.width + 2
        end
    end
end

local previous_ui, previous_mode
local offset = 0

function M.close()
    if not previous_ui then return end
    ui.set(previous_ui)
    previous_ui = nil
    map.select(previous_mode)
end

function M.open()
    if previous_ui then return end
    local mode = map.get()
    local entries = active_hints(mode)
    if not entries then return end

    local function layout(screen, state)
        local box = ui.builtin.login_box.layout(screen, state).bounds
        local width = math.min(math.max(30, box.width, entries.max_width + 4), screen.width)
        local height = math.min(math.max(box.height, #entries + 2), screen.height)
        return { bounds = {
            x = math.floor((screen.width - width) / 2),
            y = math.floor((screen.height - height) / 2),
            width = width,
            height = height,
        } }
    end

    local function draw(canvas, _, bounds)
        local border = bounds.width >= 8 and bounds.height >= 3
        local rows = border and bounds.height - 2 or bounds.height
        offset = math.max(0, math.min(offset, #entries - rows))
        canvas:fill(" ")
        for i = 1, math.min(rows, #entries) do
            canvas:text(border and 2 or 0, border and i or i - 1, entries[offset + i].text)
        end
        if not border then return end
        canvas:border()
        local title = string.sub("Keybindings", 1, bounds.width - 4)
        canvas:text(1, 0, " " .. title .. " ")
        local footer = rows < #entries and " ↑/↓ Scroll   Esc Close " or " Esc Close "
        if bounds.width < ui.text_width(footer) + 2 then footer = " Esc " end
        canvas:text(1, bounds.height - 1, footer)
    end

    offset = 0
    previous_ui = ui.get()
    previous_mode = mode
    map.select(M.mode, { exclusive = true })
    ui.add({ layout = layout, draw = draw }, { layer = 255 })
end

function M.toggle()
    if previous_ui then M.close() else M.open() end
end

function M.setup(opts)
    map.register(M.mode)
    map.set(M.mode, "<Up>", function() offset = offset - 1 end)
    map.set(M.mode, "<Down>", function() offset = offset + 1 end)
    map.set(M.mode, "<Esc>", M.close)
    if opts and opts.show_line == false then return end
    ui.add({ layout = row_layout, draw = draw_row })
end

return M
