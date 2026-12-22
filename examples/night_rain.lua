tily.setup({
    info_line = { initial_message = "Night Rain" }
})

-- Register Night Rain by combining the stars and rain animations.
tily.animation.register("Night Rain", { "stars", "rain" })

tily.animation.select("Night Rain")
