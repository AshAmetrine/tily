# Contributing to Tily

## Translations

Tily uses GNU gettext for translations. Translation files are located in the [`po`](po) directory.

You can edit translation files using any text editor or a dedicated translation editor such as [Poedit](https://poedit.net/).

### Adding a language

Create a new translation from the [`tily.pot`](po/tily.pot) template and save it as `po/<language>.po`.

For example, to add a Japanese translation using GNU gettext:

```sh
msginit --locale=ja --input=po/tily.pot --output-file=po/ja.po
```

Replace `ja` with the appropriate language code.

### Testing translations

To check a translation for errors and see how many messages have been translated, run:

```sh
msgfmt --check --statistics -o /dev/null po/ja.po
```

## Development

See [From source](README.md#from-source) for the build dependencies.
If you're using Nix, run `nix develop` to enter the development environment.

Run the following commands from the repository root:

| Command                         | Description |
|---------------------------------|-------------|
| `zig build`                     | Build Tily  |
| `zig build run -- --preview`    | Run Tily in preview mode |
| `zig build lua-reference`       | Generate the Lua API reference in `zig-out/lua-api/` |
| `zig build update-translations` | Update the translation template and existing translations |
| `nix fmt`                       | Format Zig and Nix files |

Generating the Lua API reference requires `uv` and `emmylua_doc_cli`.
