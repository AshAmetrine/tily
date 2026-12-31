<h1 align="center">
  <img alt="Tily" src="./assets/logos/tily-night-seasons.svg" />
</h1>

<p align="center">
A terminal display manager with a Lua-configurable login screen
</p>

<p align="center">
  <a href="https://github.com/AshAmetrine/tily/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/AshAmetrine/tily?style=flat-square&amp;color=405B89" /></a>
  <a href="./LICENSE"><img alt="MIT licence" src="https://img.shields.io/badge/license-MIT-405B89?style=flat-square" /></a>
</p>

<p align="center">
  <a href="#getting-started">Getting started</a>
  ·
  <a href="#customisation">Customisation</a>
  ·
  <a href="#daemon-configuration">Daemon configuration</a>
  ·
  <a href="./CONTRIBUTING.md">Contributing</a>
  ·
  <a href="https://github.com/AshAmetrine/tily/discussions/1">Showcase</a>
</p>

<p align="center">
  <img alt="Tily's Night Rain login screen" src="./assets/night-rain.gif" />
</p>

## Getting started

### Installation

#### From source

To compile Tily, you will need the following dependencies:

- Zig 0.17.0
- PAM development headers
- GNU `patch` on musl
- `gettext-runtime` on FreeBSD
- `scdoc` (optional: man page)

Run the install script from the repository root to install Tily into `/usr/local`.

- `--backend=<name>` selects the daemon backend (`embedded`, `zgsld` or `greetd`).
  Defaults to `embedded`.
- `--translations` includes translations and requires gettext.

```sh
./scripts/install.sh
```

To install Tily for greetd with translations:

```sh
./scripts/install.sh --backend=greetd --translations
```

#### NixOS

Add Tily to your flake inputs and import its NixOS module:

```nix
{
  inputs.tily.url = "github:AshAmetrine/tily";

  outputs = { nixpkgs, tily, ... }: {
    nixosConfigurations.hostname = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        tily.nixosModules.default
        ./configuration.nix
      ];
    };
  };
}
```

Then, enable Tily in your NixOS configuration:

```nix
services.displayManager.tily = {
  enable = true;
  # configFile = ./init.lua; # Defaults to /etc/tily/init.lua
};
```

You can configure the embedded daemon through `services.displayManager.tily.settings`.

### Preview

To preview the [example configuration](examples/night_rain.lua), run the following command from the repository root:

```sh
tily --preview --config examples/night_rain.lua
```

Replace `examples/night_rain.lua` with the path to your own configuration to preview it.

The preview simulates password authentication. The password is `tily`.

Use `tily --preview-autologin` to preview a five-second autologin countdown.

Preview supports live configuration reloading.

### Running Tily

> [!NOTE]
> If you're using NixOS, see the [NixOS installation instructions](#nixos).

By default, Tily runs the greeter as the `greeter` user and uses the `login` PAM service for authentication.

If the `greeter` user doesn't already exist, create it:

```sh
# Linux
sudo useradd --system --no-create-home greeter

# FreeBSD
sudo pw useradd greeter -d /nonexistent -s /usr/sbin/nologin
```

To allow Tily to remember the last logged-in user and each user's preferred session, create the following directory:

```sh
sudo install -d -m 700 -o greeter /var/lib/tily
```

#### systemd

Install the provided systemd service from the repository root:

```sh
sudo install -m 644 res/services/systemd/tily.service /etc/systemd/system/
```

If you're using another display manager, disable it first. For example, to disable LightDM:

```sh
sudo systemctl disable lightdm.service
```

Enable Tily and reboot:

```sh
sudo systemctl enable tily.service
sudo reboot
```

The provided service runs Tily on `tty1` by default.

#### FreeBSD

Install the provided rc.d script from the repository root:

```sh
sudo install -m 755 res/services/rc.d/tily /usr/local/etc/rc.d/
```

If you're using another display manager, disable it first. For example, to disable LightDM:

```sh
sudo sysrc lightdm_enable="NO"
```

The provided service runs Tily on `ttyv8` by default. To use a different virtual terminal, such as `ttyv9`, run:

```sh
sudo sysrc tily_vt="10"
```

Enable Tily and reboot:

```sh
sudo sysrc tily_enable="YES"
sudo reboot
```

## Customisation

Tily is configured using Lua. The default configuration file is `/etc/tily/init.lua`. You can specify a different file with `--config`.

To change the initial message and enable the snow animation:

```lua
tily.setup({
    info_line = { initial_message = "Welcome back" },
})

tily.animation.select("snow")
```

See the [Lua API reference](https://ashametrine.github.io/tily/) for the available configuration options and functions.

You can also browse the [Showcase](https://github.com/AshAmetrine/tily/discussions/1) for inspiration or share your own configuration.

### Validation

To check your configuration for errors, run:

```sh
tily --validate --config /etc/tily/init.lua
```

### Editor support

Tily provides Lua type definitions for autocompletion and type checking.

If you're using LuaLS or EmmyLua, create a `.luarc.json` alongside your `init.lua`:

```json
{
  "workspace.library": ["/usr/local/share/tily/meta"]
}
```

If you're using Tily's NixOS module, the path is `/run/current-system/sw/share/tily/meta`.

## Daemon configuration

By default, Tily's embedded daemon reads its configuration from `/etc/tily/daemon.toml`. You can specify a different path with `--daemon-config`.

Tily's daemon config is compatible with [Zgsld](https://github.com/ashametrine/zgsld).

See the [example daemon configuration](res/daemon.toml) to get started.

### Running with Kmscon

> [!IMPORTANT]
> This setup requires Kmscon from `main` at commit [076081b3](https://github.com/kmscon/kmscon/commit/076081b3e13ccd47b116c343e9c5aa7f7233d9d5) or later.

You can run Tily with Kmscon, which supports more colours and Unicode characters than the standard Linux console.

**kmscon.toml**

In your Kmscon configuration (`/etc/kmscon/kmscon.toml` by default), enable libseat for device access and preserve the greeter's environment.

```toml
libseat = true

[terminal]
reset-env = false
```

**daemon.toml**

In your Tily or Zgsld daemon configuration, set `greeter.wrapper` to launch the greeter inside Kmscon.

```toml
[greeter]
wrapper = ["kmscon", "--no-switchvt", "--oneshot", "--no-issue", "--login", "--"]
```

To use a separate Kmscon configuration for the greeter, add `--config` followed by the path to your configuration file.

```toml
[greeter]
wrapper = ["kmscon", "--config", "/etc/tily/kmscon.toml", "--no-switchvt", "--oneshot", "--no-issue", "--login", "--"]
```
