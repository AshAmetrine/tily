Tily Lua API
============

Tily is configured using Lua. The default configuration file is
``/etc/tily/init.lua``. You can specify a different file with ``--config``.

Getting started
---------------

See :doc:`configuration` for the available configuration options.

To change the initial message and enable the snow animation:

.. code-block:: lua

   tily.setup({
       info_line = { initial_message = "Welcome back" },
   })

   tily.animation.select("snow")

Preview and validation
----------------------

To preview your configuration with simulated authentication, run:

.. code-block:: sh

   tily --preview --config /etc/tily/init.lua

The preview password is ``tily``. Press ``Ctrl+C`` to exit.

To check your configuration for errors, run:

.. code-block:: sh

   tily --validate --config /etc/tily/init.lua

Reference
---------

.. toctree::
   :maxdepth: 1

   configuration
   appearance
   interaction
   system
   extras
