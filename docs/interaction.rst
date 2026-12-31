Interaction
===========

tily.keymap
-----------

.. lua:autofunction:: tily.keymap.set

Only the active mode handles keybindings. The built-in ``default`` mode
accepts text input. Other modes have their own independent bindings.

To cycle through animations with ``F2``:

.. code-block:: lua

   tily.keymap.set("default", "<F2>", tily.animation.next, { desc = "Next animation" })

.. lua:autofunction:: tily.keymap.register

.. lua:autofunction:: tily.keymap.select

``navigation``
   The mode used when selecting a user or session. Defaults to ``default``.

``exclusive``
   Disables login controls while the selected mode is active.
   Pass ``nil`` to ``tily.keymap.select()`` to restore normal input.

To bind ``Ctrl+U`` to delete everything before the cursor:

.. code-block:: lua

   tily.keymap.register("insert", { text_input = true })
   tily.keymap.set("insert", "<C-u>", tily.ui.input.delete_to_start)
   tily.keymap.select("insert")

.. lua:autofunction:: tily.keymap.get

Pass the handle back to ``tily.keymap.select()`` to restore the mode and
its ``exclusive`` setting.

.. lua:autoclass:: tily.keymap.Handle
   :members:
   :undoc-members:

.. lua:autofunction:: tily.keymap.bindings

Modes and their bindings appear in registration order.

.. lua:autoclass:: tily.keymap.Binding
   :members:
   :undoc-members:

Key notation
^^^^^^^^^^^^

Tily uses Vim-style key notation.

.. table::
   :align: left

   ==============  =============================================
   Key             Notation
   ==============  =============================================
   Escape          ``<Esc>``
   Enter           ``<Enter>``, ``<CR>``
   Backspace       ``<BS>``
   Delete          ``<Del>``
   Tab             ``<Tab>``
   Space           ``<Space>``
   ``<``           ``<lt>``
   Arrow keys      ``<Left>``, ``<Right>``, ``<Up>``, ``<Down>``
   Home and End    ``<Home>``, ``<End>``
   Function keys   ``<F1>``-``<F12>``
   ==============  =============================================

Modifiers can be combined, for example ``<C-S-Left>``.

.. table::
   :align: left

   ========  ======  ============
   Modifier  Prefix  Example
   ========  ======  ============
   Ctrl      ``C-``  ``<C-u>``
   Alt       ``A-``  ``<A-x>``
   Shift     ``S-``  ``<S-Left>``
   ========  ======  ============

Keys can be combined into sequences, such as ``dd``, ``gg`` and ``g<Left>``.

tily.login
----------

.. lua:autofunction:: tily.login.on_failure

``attempts``
   The number of consecutive failed login attempts.

``snapshot()``
   Returns a copy of the screen after the prompt has been cleared, or
   ``nil`` if the terminal has no drawable area. Can only be called within
   the callback.

See :ref:`cascade` for an example.

.. lua:autoclass:: tily.ui.Snapshot
   :members:
   :undoc-members:

.. lua:autoclass:: tily.ui.SnapshotCell
   :members:
   :undoc-members:

.. lua:autofunction:: tily.login.before_session

Use this hook to play a welcome animation, for example.

``start_session()``
   Starts the selected session.

``cancel()``
   Cancels the login and returns to the login screen.

The login remains pending until either function is called. Pressing ``Esc``
also cancels the login unless an exclusive keymap is active or an animation
has exclusive focus.

Tily restores the previous interface when the hook ends.

tily.timer
----------

Timers start automatically and use milliseconds. Both functions return a
:lua:class:`tily.timer.Handle`.

.. lua:autofunction:: tily.timer.once

.. lua:autofunction:: tily.timer.interval

.. lua:autoclass:: tily.timer.Handle
   :members:

To cycle through animations every five seconds and control
the timer with ``F2`` and ``F3``:

.. code-block:: lua

   local timer = tily.timer.interval(5000, tily.animation.next)

   tily.keymap.set("default", "<F2>", function() timer:stop() end, { desc = "Stop cycling" })
   tily.keymap.set("default", "<F3>", function() timer:start() end, { desc = "Start cycling" })

tily.idle
---------

.. lua:autofunction:: tily.idle.timeout

To hide the login screen after one minute of inactivity and pause
animations after five:

.. code-block:: lua

   tily.idle.timeout(60000, tily.ui.hide, tily.ui.show)
   tily.idle.timeout(300000, tily.animation.pause, tily.animation.resume)

A keypress resets all timeouts and runs the ``resume`` callbacks for
timeouts that fired. The keypress is consumed if it restores a hidden
login screen.

Timeouts only run while Tily's virtual terminal is active. Switching
back resets all timeouts.

tily.ui.input
-------------

These functions operate on the focused text field.

.. lua:autofunction:: tily.ui.input.move_left

.. lua:autofunction:: tily.ui.input.move_right

.. lua:autofunction:: tily.ui.input.move_start

.. lua:autofunction:: tily.ui.input.move_end

.. lua:autofunction:: tily.ui.input.move_first_nonblank

.. lua:autofunction:: tily.ui.input.delete_forward

.. lua:autofunction:: tily.ui.input.delete_backward

.. lua:autofunction:: tily.ui.input.delete_to_start

.. lua:autofunction:: tily.ui.input.delete_to_end

.. lua:autofunction:: tily.ui.input.clear

tily.ui.navigation
------------------

General navigation functions that apply to all login fields.

.. lua:autofunction:: tily.ui.navigation.left

.. lua:autofunction:: tily.ui.navigation.right

.. lua:autofunction:: tily.ui.navigation.up

.. lua:autofunction:: tily.ui.navigation.down
