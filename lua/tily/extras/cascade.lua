local M = {}

local function fall_cell(cell, row, below)
    local first, last = cell.x, cell.x + cell.width - 1
    for x = first, last do
        if below[x] then return false end
    end
    if math.random(10) <= 8 then
        for x = first, last do row[x], below[x] = nil, cell end
    end
    -- A randomly skipped move still keeps the effect going.
    return true
end

---@return boolean
local function fall(rows)
    local falling = false
    for y = #rows - 1, 1, -1 do
        local row, below = rows[y], rows[y + 1]
        for x, cell in pairs(row) do
            if x == cell.x and fall_cell(cell, row, below) then falling = true end
        end
    end
    return falling
end

function M.setup(opts)
    opts = opts or {}
    local attempts = opts.attempts or 5
    local wait_ms = opts.wait_ms or 2000
    assert(attempts >= 1 and attempts % 1 == 0, "attempts must be a positive integer")
    assert(wait_ms >= 0 and wait_ms < math.huge, "wait_ms must be finite and non-negative")

    local name = "cascade"
    local rows, resume_at
    ---@type string?
    local previous
    local was_paused = false

    local function restore()
        tily.animation.select(previous)
        if was_paused then tily.animation.pause() end
        rows, resume_at = nil, nil
    end

    tily.animation.register(name, {
        update = function(_, elapsed_ms)
            if not rows then return end
            if not resume_at and fall(rows) then return end
            resume_at = resume_at or elapsed_ms + wait_ms
            if elapsed_ms < resume_at then return end
            tily.animation.focus(nil)
            restore()
            tily.ui.show()
        end,
        draw = function(canvas)
            if not rows then return end
            for y, row in ipairs(rows) do
                for x, cell in pairs(row) do
                    if x == cell.x then canvas:set_cell(x, y - 1, cell.glyph, cell.attrs) end
                end
            end
        end,
    }, { cycle = false })

    tily.login.on_failure(function(count, snapshot)
        if count % attempts ~= 0 then return end
        local frame = snapshot()
        if not frame then return end
        previous = tily.animation.get()
        was_paused = tily.animation.is_paused()
        tily.animation.select(name)
        if not tily.animation.focus(name, { exclusive = true }) then
            restore()
            return
        end
        rows = {}
        for y = 1, frame.height do rows[y] = {} end
        for _, cell in ipairs(frame.cells) do
            if cell.glyph ~= " " then
                local row = rows[cell.y + 1]
                for x = cell.x, cell.x + cell.width - 1 do row[x] = cell end
            end
        end
        tily.ui.hide()
    end)
end

return M
