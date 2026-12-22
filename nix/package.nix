{
  lib,
  zigPackage,
  autoPatchelfHook,
  gettext,
  linux-pam,
  scdoc,
}:

zigPackage {
  pname = "tily";
  src = lib.cleanSource ../.;

  nativeBuildInputs = [
    autoPatchelfHook
    gettext
    scdoc
  ];
  buildInputs = [ linux-pam ];

  zigInstallFlags = [
    "-Dman-pages=enabled"
    "install-translations"
  ];

  meta = {
    description = "Terminal display manager";
    homepage = "https://github.com/AshAmetrine/tily";
    license = lib.licenses.mit;
    mainProgram = "tily";
    platforms = lib.platforms.linux;
  };
}
