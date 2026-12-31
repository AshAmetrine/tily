Extras
======

tily.extras.bigclock
--------------------

Display a large digital clock above the login box.

.. code-block:: lua

   require("tily.extras.bigclock").setup({
       glyph = "\u{2588}",
   })

``glyph``
    Character used to draw the clock. Defaults to the full block character (U+2588).

``colors``
    Colours used to draw the clock.

``position``
    A function that returns the clock's coordinates or ``nil`` to hide it.

.. _cascade:

tily.extras.cascade
-------------------

Make the contents of the login screen fall to the bottom of the terminal
after a number of failed login attempts. Input is blocked until the delay
ends.

.. code-block:: lua

   require("tily.extras.cascade").setup({
       attempts = 5,
       wait_ms = 2000,
   })

``attempts``
    Number of failed login attempts between each cascade. Defaults to ``5``.

``wait_ms``
    Time in milliseconds to wait after the animation finishes before
    restoring the login screen. Defaults to ``2000``.

tily.extras.doom
----------------

Register a DOOM-style fire animation.

.. code-block:: lua

   require("tily.extras.doom").setup({
       height = 2 / 3,
   })

   tily.animation.select("doom")

``height``
    Fraction of the terminal height occupied by the fire. Must be greater
    than ``0`` and at most ``1``. Defaults to ``2 / 3``.

``palette``
    Colour palette used by the fire. Accepts ``"shaded"`` or ``"rgb"``.
    Defaults to ``"shaded"`` in 8-colour mode and ``"rgb"`` otherwise.

tily.extras.key_hints
---------------------

Show keybindings with a ``desc`` from the active keymap.

.. code-block:: lua

   local hints = require("tily.extras.key_hints")
   hints.setup()

   tily.keymap.set({ "default", hints.mode }, "<F1>", hints.toggle, { desc = "Keybindings" })
   tily.keymap.set("default", "<F2>", tily.animation.next, { desc = "Next animation" })

Press ``F1`` to toggle the full list, ``Up`` and ``Down`` to scroll,
and ``Esc`` to close it.

``show_line``
    Show key hints at the top of the screen. Defaults to ``true``.

tily.extras.vi
--------------

Enable Vi-style keybindings.

.. code-block:: lua

   require("tily.extras.vi").setup()
