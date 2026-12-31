System
======

tily.cmd
--------

.. lua:autofunction:: tily.cmd.spawn

To increase the screen brightness with ``F7``:

.. code-block:: lua

   tily.keymap.set("default", "<F7>", function()
       tily.cmd.spawn({ "brightnessctl", "set", "+10%" })
   end, { desc = "Brightness up" })

tily.log
--------

Log messages are written to standard error.

.. code-block:: lua

   tily.log.info("Configuration loaded")

.. lua:autofunction:: tily.log.info

.. lua:autofunction:: tily.log.warn

.. lua:autofunction:: tily.log.err

.. lua:autofunction:: tily.log.debug

tily.system
-----------

.. lua:autofunction:: tily.system.date

To format the date as ``2026-12-21``:

.. code-block:: lua

   local date = tily.system.date("%Y-%m-%d")

See `strftime <https://pubs.opengroup.org/onlinepubs/9799919799/functions/strftime.html>`_ for the available format specifiers.

.. lua:autofunction:: tily.system.hostname

.. lua:autofunction:: tily.system.battery

.. lua:autoclass:: Battery
   :members:
   :undoc-members:

.. lua:autofunction:: tily.system.batteries

.. lua:autoclass:: NamedBattery
   :members:
   :undoc-members:

.. lua:autoalias:: BatteryStatus

.. lua:autofunction:: tily.system.keyboard

.. lua:autoclass:: Keyboard
   :members:
   :undoc-members:


