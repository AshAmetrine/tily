local M = {}

local glyph_width = 5
local glyph_gap = 1
local clock_width = 5 * glyph_width + 4 * glyph_gap
local clock_height = 5
local patterns = {
    ["0"] = {
        "#####",
        "##.##",
        "##.##",
        "##.##",
        "#####",
    },
    ["1"] = {
        "...##",
        "...##",
        "...##",
        "...##",
        "...##",
    },
    ["2"] = {
        "#####",
        "...##",
        "#####",
        "##...",
        "#####",
    },
    ["3"] = {
        "#####",
        "...##",
        "#####",
        "...##",
        "#####",
    },
    ["4"] = {
        "##.##",
        "##.##",
        "#####",
        "...##",
        "...##",
    },
    ["5"] = {
        "#####",
        "##...",
        "#####",
        "...##",
        "#####",
    },
    ["6"] = {
        "#####",
        "##...",
        "#####",
        "##.##",
        "#####",
    },
    ["7"] = {
        "#####",
        "...##",
        "...##",
        "...##",
        "...##",
    },
    ["8"] = {
        "#####",
        "##.##",
        "#####",
        "##.##",
        "#####",
    },
    ["9"] = {
        "#####",
        "##.##",
        "#####",
        "...##",
        "...##",
    },
    [":"] = {
        ".....",
        "..#..",
        ".....",
        "..#..",
        ".....",
    },
}

---@type table<string, { x: integer, y: integer }[]?>
local glyphs = {}
for char, rows in pairs(patterns) do
    local cells = {}
    for y, row in ipairs(rows) do
        for x = 1, #row do
            if row:sub(x, x) == "#" then
                cells[#cells + 1] = { x = x - 1, y = y - 1 }
            end
        end
    end
    glyphs[char] = cells
end

function M.setup(opts)
    opts = opts or {}
    local fill_glyph = opts.glyph or "█"

    tily.ui.add({
        refresh_interval_ms = 1000,
        layout = function(screen, state)
            local x, y
            if opts.position then
                x, y = opts.position(screen, state, {
                    width = clock_width,
                    height = clock_height,
                })
                if x == nil or y == nil then
                    return
                end
            else
                local box = tily.ui.builtin.login_box.layout(screen, state).bounds
                y = box.y - clock_height - 1
                if y < 0 then
                    return
                end
                x = math.max(0, math.floor((screen.width - clock_width) / 2))
            end

            ---@type Rect
            local bounds = { x = x, y = y, width = clock_width, height = clock_height }
            return { bounds = bounds }
        end,
        draw = function(canvas)
            local time = tily.system.date("%H:%M:%S")
            if not time then
                return
            end

            local seconds = tonumber(time:sub(7, 8))
            local show_colon = not seconds or seconds % 2 == 0

            for i = 1, 5 do
                local char = time:sub(i, i)
                if char == ":" and not show_colon then char = " " end
                local glyph = glyphs[char]
                if glyph then
                    local glyph_x = (i - 1) * (glyph_width + glyph_gap)
                    for _, cell in ipairs(glyph) do
                        canvas:set_cell(glyph_x + cell.x, cell.y, fill_glyph, opts.colors)
                    end
                end
            end
        end,
    })
end

return M
