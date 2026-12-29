local M = {}

-- These colours map to red, yellow and white in 8-colour mode.
local colors = { "#dc3026", "#f5b536", "#fff0c5" }
local shades = { "░", "▒", "▓", "█" }
local levels_per_shade = 3

-- One colour per heat level, interpolated from dark red to white.
local rgb_colors = {
    "#120304", "#1c0404", "#260404", "#300504", "#390605", "#430705",
    "#4d0705", "#570805", "#610b05", "#6c0d06", "#761006", "#801207",
    "#8a1507", "#951707", "#9f1a08", "#a91c08", "#b12409", "#ba2b0a",
    "#c2330b", "#cb3b0c", "#d3420d", "#db4a0e", "#e4510f", "#ec5910",
    "#ef6815", "#f1771b", "#f48620", "#f79526", "#faa42b", "#fcb331",
    "#ffc236", "#ffce5e", "#ffda86", "#ffe7af", "#fff3d7", "#ffffff",
}

local function makePalette(mode)
    if mode == nil then
        mode = tily.color_mode() == "8" and "shaded" or "rgb"
    end

    local palette = {}
    if mode == "rgb" then
        for i, color in ipairs(rgb_colors) do
            palette[i] = { glyph = "█", fg = color }
        end
    else
        local previous
        for _, color in ipairs(colors) do
            for _, glyph in ipairs(shades) do
                local cell = { glyph = glyph, fg = color, bg = previous }
                for _ = 1, levels_per_shade do
                    palette[#palette + 1] = cell
                end
            end
            previous = color
        end
    end

    return palette
end

---@param opts? { height?: number, palette?: "shaded"|"rgb" }
function M.setup(opts)
    opts = opts or {}
    local height_fraction = opts.height
    if height_fraction == nil then height_fraction = 2 / 3 end
    assert(
        type(height_fraction) == "number" and height_fraction > 0 and height_fraction <= 1,
        "height must be a number greater than 0 and at most 1"
    )

    ---@type string?
    local mode = opts.palette
    assert(mode == nil or mode == "shaded" or mode == "rgb", "palette must be 'shaded' or 'rgb'")

    local palette
    local width, height = 0, 0
    local heat, cooling, chunks = {}, {}, {}
    ---@type string?
    local pixels

    local function resize(screen)
        if screen.width == 0 or screen.height == 0 then
            return false
        end
        if not palette then palette = makePalette(mode) end
        local fire_height = math.ceil(screen.height * height_fraction)
        if width == screen.width and height == fire_height then
            return true
        end

        width, height = screen.width, fire_height
        local max_heat = #palette
        local source = width * (height - 1)
        heat, cooling, chunks = {}, {}, {}
        for i = 1, source do heat[i] = 0 end
        for i = source + 1, width * height do heat[i] = max_heat end

        -- Spread the cooling across rows so even the hottest tip fades out.
        local cooled = 0
        for row = height - 1, 1, -1 do
            local total = math.floor(max_heat * (height - row) / (height - 1))
            cooling[row] = total - cooled
            cooled = total
        end
        pixels = nil
        return true
    end

    tily.animation.register("doom", {
        update = function(screen)
            if not resize(screen) then return end

            for x = 1, width do
                for row = 1, height - 1 do
                    local start = (row - 1) * width
                    ---@type integer
                    local level = heat[start + width + x]
                    if level == 0 then
                        heat[start + x] = 0
                    else
                        local drift = math.random(0, 3)
                        -- Clamp horizontally so heat always moves up one row.
                        local column = math.max(1, math.min(width, x + 1 - drift))
                        heat[start + column] = math.max(0, level - cooling[row] - drift % 2)
                    end
                end
            end
            pixels = nil
        end,
        draw = function(canvas, screen)
            if not resize(screen) then return end

            if not pixels then
                local chunk_size = 256
                local count = #heat
                for i = 1, math.ceil(count / chunk_size) do
                    local first = (i - 1) * chunk_size + 1
                    local last = math.min(first + chunk_size - 1, count)
                    chunks[i] = string.char(unpack(heat, first, last))
                end
                pixels = table.concat(chunks)
            end
            canvas:blit(0, screen.height - height, width, pixels, palette)
        end,
    })
end

return M
