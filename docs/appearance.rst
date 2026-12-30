Appearance
==========

tily.animation
--------------

Tily includes five built-in animations:
``snow``, ``stars``, ``rain``, ``vines`` and ``leaves``.

.. lua:autofunction:: tily.animation.select

.. lua:autofunction:: tily.animation.get

.. lua:autoclass:: tily.animation.Handle
   :members:

.. lua:autofunction:: tily.animation.list

.. lua:autofunction:: tily.animation.next

.. lua:autofunction:: tily.animation.prev

To cycle through animations using ``F2`` and ``F3``:

.. code-block:: lua

   tily.keymap.set("F2", tily.animation.prev, { desc = "Previous animation" })
   tily.keymap.set("F3", tily.animation.next, { desc = "Next animation" })

To cycle through animations automatically every five seconds:

.. code-block:: lua

   tily.timer.interval(5000, tily.animation.next)

.. lua:autofunction:: tily.animation.pause

.. lua:autofunction:: tily.animation.resume

.. lua:autofunction:: tily.animation.is_paused

To pause or resume the current animation using ``F4``:

.. code-block:: lua

   tily.keymap.set("F4", function()
       if tily.animation.is_paused() then
           tily.animation.resume()
       else
           tily.animation.pause()
       end
   end, { desc = "Pause or resume animation" })

Selecting a different animation clears the pause.

.. lua:autofunction:: tily.animation.register

.. code-block:: lua

   local animation = tily.animation
   local night_rain = animation.register("Night Rain", { "stars", "rain" })
   animation.select("Night Rain")
   assert(animation.get() == night_rain)

Anonymous animations are excluded from ``list()``, ``next()`` and ``prev()``.

.. code-block:: lua

   local animation = tily.animation
   local effect = animation.register(nil, { "stars", "snow" })

   tily.keymap.set("F5", function()
       local previous = animation.get()
       if previous == effect then return end
       animation.select(effect)
       tily.timer.once(5000, function()
           if animation.get() == effect then animation.select(previous) end
       end)
   end)

.. lua:autoalias:: tily.animation.Entry

.. lua:autoclass:: tily.animation.Placement
   :members:
   :undoc-members:

Drawing layers
^^^^^^^^^^^^^^

Layers determine the order in which animations and UI components are drawn.
Layers range from ``0`` to ``255``, with lower layers drawn first.

.. table::
   :align: left

   ==================  =============
   \                   Default layer
   ==================  =============
   Animations          64
   UI scene            128
   Animation overlays  160
   UI foreground       192
   ==================  =============

Custom animations
^^^^^^^^^^^^^^^^^

Use ``update`` to advance the animation and ``draw`` to render it.
While paused, Tily skips ``update`` but still calls ``draw`` when the screen
needs redrawing.

``elapsed_ms`` is the time in milliseconds since the animation was
selected, excluding time spent paused.

To create a shooting star that moves diagonally across the screen,
leaving a fading trail:

.. code-block:: lua

   local x, y = 0, 0
   local trail = { "*", "+", "·", "." }

   tily.animation.register("Shooting Star", {
       update = function(screen)
           x, y = x + 1, y + 1

           if x >= screen.width or y >= screen.height then
               x = math.random(0, screen.width - 1)
               y = 0
           end
       end,
       draw = function(canvas)
           for i, glyph in ipairs(trail) do
               local offset = i - 1
               if x >= offset and y >= offset then
                   canvas:set_cell(x - offset, y - offset, glyph)
               end
           end
       end,
   })

   tily.animation.select("Shooting Star")

You can also combine custom animations with built-in animations:

.. code-block:: lua

   tily.animation.register("Meteor Shower", { "stars", "Shooting Star" })
   tily.animation.select("Meteor Shower")

.. lua:autoclass:: tily.animation.Definition
   :members:
   :undoc-members:

See :lua:class:`tily.ui.Canvas` for the available drawing functions.

.. lua:autofunction:: tily.animation.focus

A focused animation receives keyboard input instead of the login screen
and cannot be replaced. Press ``Esc`` to release non-exclusive focus.

Normal focus requires a ``keymap``. Exclusive focus blocks global keybindings
and the default ``Esc`` behaviour. It resumes a paused animation and prevents
pausing. Without a keymap, it consumes all input.

Focus requests fail during authentication or while an exclusive keymap or
animation has control. Focus cannot be changed during layout or drawing.

To play rain for three seconds before starting the session:

.. code-block:: lua

   tily.login.before_session(function(start_session)
       tily.animation.select("rain")
       tily.animation.focus("rain", { exclusive = true })
       tily.timer.once(3000, start_session)
   end)

Tily releases focus when the session starts or is cancelled.

tily.ui
-------

The login screen consists of UI components. Each component defines its
position and size through a ``layout`` callback and draws its contents
using a canvas.

.. lua:autofunction:: tily.ui.add

To display a clock in the bottom-right corner of the screen:

.. code-block:: lua

   tily.ui.add({
       refresh_interval_ms = 1000,
       layout = function(screen)
           if screen.width < 8 or screen.height < 1 then return end

           return {
               bounds = {
                   x = screen.width - 8,
                   y = screen.height - 1,
                   width = 8,
                   height = 1,
               },
           }
       end,
       draw = function(canvas)
           local time = tily.system.date("%H:%M:%S")
           if time then canvas:text(0, 0, time) end
       end,
   })

Canvas coordinates are relative to the component's bounds.
Return ``nil`` from ``layout`` to hide the component.

.. lua:autofunction:: tily.ui.refresh_layout

Call ``tily.ui.refresh_layout()`` when a callback changes a value used by
``layout``.

.. code-block:: lua

   local visible = true
   tily.keymap.set("F5", function()
       visible = not visible
       tily.ui.refresh_layout()
   end)

   tily.ui.add({
       layout = function(screen)
           if visible then
               return { bounds = { x = 0, y = 0, width = screen.width, height = 1 } }
           end
       end,
       draw = function(canvas)
           canvas:text(0, 0, "Press F5 to hide this message")
       end,
   })

Set ``refresh_interval_ms`` to redraw the UI periodically while the component
is visible. The interval is specified in milliseconds.

Use ``update(screen, elapsed_ms)`` to animate a component. Tily calls it on
every tick while the component is visible. ``elapsed_ms`` is the time in
milliseconds since the interface became active.

To move a marker across the top of the screen:

.. code-block:: lua

   local x = 0

   tily.ui.add({
       layout = function(screen)
           return {
               bounds = { x = 0, y = 0, width = screen.width, height = 1 },
           }
       end,
       update = function(screen, elapsed_ms)
           x = math.floor(elapsed_ms / 50) % screen.width
       end,
       draw = function(canvas)
           canvas:text(x, 0, "*")
       end,
   })

.. lua:autoclass:: tily.ui.Component
   :members:
   :undoc-members:

.. lua:autoalias:: tily.ui.Draw

.. lua:autoclass:: Layout
   :members:
   :undoc-members:

.. lua:autofunction:: tily.ui.text_width

.. lua:autofunction:: tily.ui.collisions

.. lua:autoclass:: tily.ui.AddOptions
   :members:
   :undoc-members:

See :lua:class:`tily.ui.Canvas` for the available drawing functions.

.. lua:autofunction:: tily.ui.get

.. lua:autoclass:: tily.ui.Interface

.. lua:autofunction:: tily.ui.set

To display only the built-in login box without key hints:

.. code-block:: lua

   tily.ui.set({
       tily.ui.builtin.login_box,
   })

To toggle between the current interface and the built-in login box with ``F5``:

.. code-block:: lua

   local previous

   tily.keymap.set("F5", function()
       if previous then
           tily.ui.set(previous)
           previous = nil
       else
           previous = tily.ui.get()
           tily.ui.set({ tily.ui.builtin.login_box })
       end
   end)

If a required login field is missing, Tily falls back to the built-in layout.

You cannot call ``tily.ui.set()`` or ``tily.ui.add()`` from a component's
``layout``, ``update`` or drawing callbacks.

.. lua:autofunction:: tily.ui.focus

To focus the info line at startup:

.. code-block:: lua

   tily.ui.focus("info_line")

If the requested field is unavailable, Tily focuses the first available
field. Focus cannot be changed during layout or drawing.

To focus the session selector using ``F5``:

.. code-block:: lua

   tily.keymap.set("F5", function()
       tily.ui.focus("session")
   end, { desc = "Select session" })

.. lua:autofunction:: tily.ui.hide

.. lua:autofunction:: tily.ui.show

To hide the login screen using ``F6``:

.. code-block:: lua

   tily.keymap.set("F6", tily.ui.hide, { desc = "Hide login screen" })

Press ``Esc`` to restore the login screen.

Canvas
^^^^^^

.. lua:autoclass:: tily.ui.Canvas
   :members:
   :undoc-members:

.. lua:autoclass:: tily.ui.Colors
   :members:
   :undoc-members:

.. lua:autoalias:: Color

Use ``canvas:blit()`` to draw a grid of cells in a single call.

Each byte in ``pixels`` is an index into the palette.
A value of ``0`` leaves the underlying cell unchanged.

.. code-block:: lua

   local palette = {
       { glyph = "*", fg = "yellow" },
       { glyph = "+", fg = "white" },
   }

   local pixels = string.char(
       0, 1, 0,
       1, 2, 1,
       0, 1, 0
   )

   canvas:blit(0, 0, 3, pixels, palette)

.. lua:autoclass:: tily.ui.BlitCell
   :members:
   :undoc-members:

tily.ui.builtin.login_box
-------------------------

.. lua:autofunction:: tily.ui.builtin.login_box.setup

To change the title and width of the login box:

.. code-block:: lua

   tily.ui.builtin.login_box.setup({
       title = "Welcome back",
       width = 60,
   })

.. lua:autoclass:: tily.ui.builtin.login_box.Options
   :members:
   :undoc-members:

.. lua:autofunction:: tily.ui.builtin.login_box.layout

.. lua:autofunction:: tily.ui.builtin.login_box.draw_scene

.. lua:autofunction:: tily.ui.builtin.login_box.draw_foreground

.. lua:autofunction:: tily.ui.builtin.login_box.draw_background

.. lua:autofunction:: tily.ui.builtin.login_box.draw_content

To display the login box without a border:

.. code-block:: lua

   local box = tily.ui.builtin.login_box

   tily.ui.set({
       {
           layout = box.layout,
           draw_scene = box.draw_background,
           draw_foreground = box.draw_content,
       },
       tily.ui.builtin.key_hints,
   })

tily.ui.builtin.key_hints
-------------------------

The default login screen shows hints for function keys with a ``desc``.
If you replace the layout with ``tily.ui.set()``, include
``tily.ui.builtin.key_hints`` to display them.

.. lua:autofunction:: tily.ui.builtin.key_hints.layout

.. lua:autofunction:: tily.ui.builtin.key_hints.draw_foreground

To toggle key hints with ``F1``:

.. code-block:: lua

   local hints = tily.ui.builtin.key_hints
   local visible = true

   tily.keymap.set("F1", function()
       visible = not visible
       tily.ui.refresh_layout()
   end, { desc = "Toggle hints" })

   tily.ui.set({
       tily.ui.builtin.login_box,
       {
           layout = function(screen, state)
               if visible then
                   return hints.layout(screen, state)
               end
           end,
           draw_foreground = hints.draw_foreground,
       },
   })

tily.ui.prompt
--------------

The default mask character for hidden prompts is ``*``. To change it, set
``prompt.mask`` to a Unicode character that occupies one terminal cell.

.. code-block:: lua

   tily.setup({ prompt = { mask = "•" } })

Set ``prompt.mask`` to ``""`` to hide input and keep the cursor at the start
of the field.

.. lua:autofunction:: tily.ui.prompt.toggle_mask

To toggle password visibility with ``F4``:

.. code-block:: lua

   tily.keymap.set("F4", tily.ui.prompt.toggle_mask, {
       desc = "Toggle mask",
   })

This also works when ``prompt.mask`` is an empty string.
