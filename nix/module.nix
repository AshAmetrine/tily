{ self }:
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  displayManager = config.services.displayManager;
  cfg = displayManager.tily;
  inherit (displayManager) autoLogin defaultSession;
  inherit (displayManager.sessionData) autologinSession desktops;
  toml = pkgs.formats.toml { };
  xserver = config.services.xserver;
  tty = "tty${toString cfg.vt}";
  sessionPamService = "tily";
  greeterPamService = "tily-greeter";
  pamModules = "${config.security.pam.package}/lib/security";

  xserverWrapper = pkgs.writeShellScript "tily-xserver" ''
    exec ${lib.escapeShellArg xserver.displayManager.xserverBin} \
      ${toString xserver.displayManager.xserverArgs} "$@"
  '';

  greeterUser = cfg.settings.greeter.user;
  daemonConfig = toml.generate "tily-daemon.toml" cfg.settings;
in
{
  options.services.displayManager.tily = {
    enable = lib.mkEnableOption "the Tily display manager";

    package = lib.mkPackageOption self "tily" {
      default = [
        "packages"
        pkgs.stdenv.hostPlatform.system
        "tily"
      ];
      pkgsText = "self";
    };

    vt = lib.mkOption {
      type = lib.types.ints.between 1 63;
      default = 1;
      description = "Virtual terminal for the Tily greeter. Takes precedence over settings.vt.";
    };

    settings = lib.mkOption {
      type = toml.type;
      default = { };
      description = "Tily daemon configuration, serialized to TOML.";
    };

    configFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Lua configuration file. Defaults to Tily's usual /etc/tily/init.lua.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = autoLogin.enable -> (cfg.settings.autologin.session or null) != null;
        message = "Tily autologin requires an available desktop session or an explicit autologin session.";
      }
    ];

    environment = {
      systemPackages = [ cfg.package ];
      pathsToLink = [ "/share/tily" ];
    };

    services.displayManager = {
      enable = true;
      tily.settings = {
        vt = lib.mkForce { number = cfg.vt; };
        greeter = {
          user = lib.mkDefault "tily";
          service_name = lib.mkDefault greeterPamService;
        };
        session = {
          service_name = lib.mkDefault sessionPamService;
          session_dirs = lib.mkDefault (
            [
              {
                path = "${desktops}/share/wayland-sessions";
                kind = "wayland";
              }
            ]
            ++ lib.optional xserver.enable {
              path = "${desktops}/share/xsessions";
              kind = "x11";
            }
          );
        };
        autologin = lib.mkIf autoLogin.enable {
          user = lib.mkDefault autoLogin.user;
          session = lib.mkIf (autologinSession != null) (
            lib.mkDefault {
              desktop = autologinSession;
            }
          );
        };
        x11 = lib.mkIf xserver.enable {
          command = lib.mkDefault [ "${xserverWrapper}" ];
        };
      };
    };
    services.xserver = lib.mkIf xserver.enable {
      # ZGSLD supplies the display number to Xorg.
      display = null;
      displayManager.lightdm.enable = false;
    };

    users.users.${greeterUser} = {
      isSystemUser = true;
      group = greeterUser;
    };
    users.groups.${greeterUser} = { };
    systemd.tmpfiles.rules = [ "d /var/lib/tily 0700 ${greeterUser} ${greeterUser} -" ];

    security.pam.services = {
      ${sessionPamService} = {
        useDefaultRules = false;
        rules = lib.genAttrs [ "auth" "account" "password" "session" ] (
          stack:
          utils.pam.autoOrderRules [
            {
              name = "login";
              control = if stack == "auth" || stack == "password" then "substack" else "include";
              modulePath = "login";
            }
          ]
        );
      };

      ${greeterPamService} = {
        startSession = true;
        setLoginUid = false;
        unixAuth = false;
      };

      zgsld-autologin = {
        useDefaultRules = false;
        rules = {
          auth = utils.pam.autoOrderRules [
            {
              name = "nologin";
              control = "requisite";
              modulePath = "${pamModules}/pam_nologin.so";
            }
            {
              name = "normal-user";
              control = "required";
              modulePath = "${pamModules}/pam_succeed_if.so";
              settings.quiet = true;
              args = lib.mkBefore [
                "uid"
                ">="
                "1000"
              ];
            }
            {
              name = "permit";
              control = "required";
              modulePath = "${pamModules}/pam_permit.so";
            }
          ];
        }
        // lib.genAttrs [ "account" "password" "session" ] (
          _:
          utils.pam.autoOrderRules [
            {
              name = sessionPamService;
              control = "include";
              modulePath = sessionPamService;
            }
          ]
        );
      };
    };

    systemd.services."autovt@${tty}".enable = false;
    systemd.services.tily = {
      description = "Tily display manager";
      aliases = [ "display-manager.service" ];
      wantedBy = [ "graphical.target" ];
      wants = [ "systemd-user-sessions.service" ];
      after = [
        "systemd-user-sessions.service"
        "systemd-logind.service"
        "plymouth-quit-wait.service"
        "getty@${tty}.service"
      ];
      conflicts = [ "getty@${tty}.service" ];
      restartIfChanged = false;
      serviceConfig = {
        Type = "idle";
        ExecStart = utils.escapeSystemdExecArgs (
          [
            (lib.getExe cfg.package)
            "--daemon-config"
            daemonConfig
          ]
          ++ lib.optionals (defaultSession != null) [
            "--default-session"
            defaultSession
          ]
          ++ lib.optionals (cfg.configFile != null) [
            "--config"
            "${cfg.configFile}"
          ]
        );
        Restart = "on-failure";
        RestartSec = "1s";
      };
    };
  };
}
