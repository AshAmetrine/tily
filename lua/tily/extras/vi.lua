local M = {}

function M.setup()
    local map = tily.keymap
    local input = tily.ui.input
    local nav = tily.ui.navigation
    map.register("n", { label = "normal" })
    map.register("i", { label = "insert", text_input = true })

    map.set("n", "h", nav.left)
    map.set("n", "j", nav.down)
    map.set("n", "k", nav.up)
    map.set("n", "l", nav.right)
    map.set("n", "0", input.move_start)
    map.set("n", "^", input.move_first_nonblank)
    map.set("n", "$", function()
        input.move_end()
        input.move_left()
    end)

    map.set("n", "x", input.delete_forward)
    map.set("n", "dd", input.clear)
    map.set("n", "D", function()
        input.delete_to_end()
        input.move_left()
    end)
    map.set("n", "C", function()
        input.delete_to_end()
        map.select("i")
    end)

    map.set("n", "i", function() map.select("i") end)
    map.set("n", "I", function()
        input.move_first_nonblank()
        map.select("i")
    end)
    map.set("n", "a", function()
        input.move_right()
        map.select("i")
    end)
    map.set("n", "A", function()
        input.move_end()
        map.select("i")
    end)
    map.set("i", "<Esc>", function()
        input.move_left()
        map.select("n")
    end)
    map.select("i", { navigation = "n" })
end

return M
