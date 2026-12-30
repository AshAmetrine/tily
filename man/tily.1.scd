TILY(1) "https://github.com/ashametrine/tily"

# NAME

tily - Lua-configurable terminal greeter

# SYNOPSIS

*tily* [_options_]

# DESCRIPTION

*tily* is a terminal greeter for ZGSLD or greetd, depending on the
backend selected at build time.

# OPTIONS

*-h*, *--help*
	Show help and exit.

*-v*, *--version*
	Show the version and build features, then exit.

*-c*, *--config* _path_
	Use the specified Lua configuration file.

*--validate*
	Check the configuration for errors and exit.

*--default-session* _id_
	Preselect the specified session if no saved session is available.
	Use the desktop filename without the _.desktop_ suffix.

*--preview*
	Preview the greeter with simulated authentication.
	The preview password is *tily*. Press Ctrl+C to exit.

*--preview-autologin*
	Preview a five-second autologin countdown.
	Press Ctrl+C to exit or any other key to cancel the countdown.

# FILES

_/etc/tily/init.lua_
	Default greeter configuration file.

_/var/lib/tily/state.json_
	Last logged-in user and each user's preferred session.
