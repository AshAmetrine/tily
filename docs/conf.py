from sphinx_lua_ls.domain import LuaDomain

project = "Tily Lua API"
extensions = ["sphinx_lua_ls"]
lua_ls_backend = "emmylua"
lua_ls_auto_install = False
lua_ls_lua_version = "jit"

html_theme = "furo"
html_favicon = "../assets/icons/favicon.svg"
html_use_index = False
html_show_sourcelink = False
html_copy_source = False


class FilteredLuaDomain(LuaDomain):
    def get_objects(self):
        for name, display, kind, docname, anchor, priority in super().get_objects():
            # Negative priority keeps these objects linkable and out of HTML search.
            if docname == "types":
                priority = -1
            yield name, display, kind, docname, anchor, priority


def setup(app):
    app.add_domain(FilteredLuaDomain, override=True)
