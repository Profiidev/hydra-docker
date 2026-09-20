{
  description = "Hydra CI container image";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # NixOS/hydra PR #1847, generic OIDC login. Only used by the `image-oidc`
    # output; the plain `image` output stays on nixpkgs' hydra.
    hydra-oidc.url = "github:DigitalBrewStudios/hydra/kjtsanaktsidis/oidc";
  };

  outputs = { self, nixpkgs, hydra-oidc }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f:
        nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in {
      packages = forAllSystems (pkgs:
        let
          # All config files are written only if missing, so any of them can be
          # replaced by a bind mount or a named volume without rebuilding the
          # image.
          entrypoint = pkgs.writeShellScriptBin "hydra-entrypoint" ''
            set -eu

            # nixpkgs' hydra reads HYDRA_DBI, the OIDC branch reads
            # HYDRA_DATABASE_URL. Set both and either image starts.
            if [ -z "''${HYDRA_DBI:-}''${HYDRA_DATABASE_URL:-}" ]; then
              echo "set HYDRA_DBI and HYDRA_DATABASE_URL, see README.md" >&2
              exit 1
            fi
            export HYDRA_DATA="''${HYDRA_DATA:-/var/lib/hydra}"
            export HYDRA_CONFIG="''${HYDRA_CONFIG:-/etc/hydra/hydra.conf}"
            export NIX_REMOTE=""

            mkdir -p "$HYDRA_DATA" /etc/hydra /etc/nix /var/log \
              /nix/var/nix/{db,gcroots,profiles,temproots,userpool} \
              /nix/var/nix/gcroots/per-user/root /nix/var/nix/profiles/per-user/root

            if [ ! -e /etc/nix/nix.conf ]; then
              cat > /etc/nix/nix.conf <<'EOF'
            experimental-features = nix-command flakes
            # Builds run as root inside the container; no nixbld users exist.
            build-users-group =
            # Needs --privileged or seccomp/apparmor tweaks to enable.
            sandbox = false
            substituters = https://cache.nixos.org
            EOF
            fi

            if [ ! -e /etc/nix/machines ]; then
              echo 'localhost ${pkgs.stdenv.hostPlatform.system} - 8 1 kvm,nixos-test,big-parallel,benchmark - -' \
                > /etc/nix/machines
            fi

            if [ ! -e "$HYDRA_CONFIG" ]; then
              cat > "$HYDRA_CONFIG" <<EOF
            using_frontend_proxy = 0
            base_uri = ''${HYDRA_BASE_URI:-http://localhost:3000}
            notification_sender = ''${HYDRA_NOTIFICATION_SENDER:-hydra@localhost}
            max_servers = 10
            max_output_size = 4294967296
            queue_runner_endpoint = ''${HYDRA_QUEUE_RUNNER_ENDPOINT:-http://127.0.0.1:8080}
            EOF
            fi

            # The OIDC build's queue runner is a Rust service with its own TOML
            # config instead of HYDRA_DATA / hydra.conf.
            if [ -n "''${HYDRA_QUEUE_RUNNER_CONFIG:-}" ] && [ ! -e "$HYDRA_QUEUE_RUNNER_CONFIG" ]; then
              cat > "$HYDRA_QUEUE_RUNNER_CONFIG" <<EOF
            hydraDataDir = "$HYDRA_DATA"
            dbUrl = "''${HYDRA_DATABASE_URL:-}"
            useSubstitutes = true
            EOF
            fi

            hydra-init

            # Local Hydra accounts. Skip it if you authenticate through OIDC only.
            if [ -n "''${HYDRA_ADMIN_PASSWORD:-}" ]; then
              hydra-create-user "''${HYDRA_ADMIN_USER:-admin}" \
                --password "$HYDRA_ADMIN_PASSWORD" --role admin
            fi

            hydra-evaluator & evaluator=$!

            if [ -n "''${HYDRA_QUEUE_RUNNER_CONFIG:-}" ]; then
              hydra-queue-runner --config-path "$HYDRA_QUEUE_RUNNER_CONFIG" \
                --rest-bind 127.0.0.1:8080 --grpc-bind 127.0.0.1:50051 & queue=$!
            else
              hydra-queue-runner & queue=$!
            fi
            hydra-server -h "''${HYDRA_LISTEN_HOST:-0.0.0.0}" -p "''${HYDRA_PORT:-3000}" & server=$!

            trap 'kill $evaluator $queue $server 2>/dev/null || true' INT TERM
            # ponytail: no supervisor. First process to die takes the container
            # down and the restart policy brings it back.
            wait -n
            kill $evaluator $queue $server 2>/dev/null || true
            wait || true
            exit 1
          '';

          tools = with pkgs; [
            nix git openssh gnutar gzip xz bzip2 curl
            coreutils findutils gnugrep gnused procps shadow shadow.su bashInteractive
          ];

          mkImage = { name, hydraPkgs, extraEnv ? [ ] }:
            pkgs.dockerTools.buildLayeredImage {
              inherit name;
              tag = "latest";
              maxLayers = 120;

              contents = hydraPkgs ++ tools ++ [
                entrypoint
                pkgs.cacert
                pkgs.dockerTools.fakeNss
                pkgs.dockerTools.usrBinEnv
                pkgs.dockerTools.binSh
              ];

              config = {
                Entrypoint = [ "${entrypoint}/bin/hydra-entrypoint" ];
                ExposedPorts."3000/tcp" = { };
                WorkingDir = "/var/lib/hydra";
                Env = [
                  "PATH=${pkgs.lib.makeBinPath (hydraPkgs ++ tools)}"
                  "HYDRA_DATA=/var/lib/hydra"
                  "HYDRA_CONFIG=/etc/hydra/hydra.conf"
                  "NIX_SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
                  "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
                  "USER=root"
                  "LOGNAME=root"
                  "HOME=/var/lib/hydra"
                  "LANG=C.UTF-8"
                ] ++ extraEnv;
              };
            };

          image = mkImage {
            name = "hydra";
            hydraPkgs = [ pkgs.hydra ];
          };

          oidcPkgs = hydra-oidc.packages.${pkgs.stdenv.hostPlatform.system};

          # PR #1847 hardcodes the hydra_roles claim and takes its values as
          # Hydra role names. The patch adds roles_claim and a <role_mapping>
          # block, so a provider that can only present its own group names
          # works too.
          oidcHydra = oidcPkgs.hydra.overrideAttrs (old: {
            patches = (old.patches or [ ]) ++ [ ./patches/oidc-role-mapping.patch ];
          });
        in {
          inherit entrypoint image;
          default = image;

          # nixpkgs' hydra, plus generic OIDC providers configured in hydra.conf.
          image-oidc = mkImage {
            name = "hydra-oidc";
            hydraPkgs = [
              oidcHydra
              oidcPkgs.hydra-evaluator
              oidcPkgs.hydra-queue-runner
            ];
            extraEnv = [ "HYDRA_QUEUE_RUNNER_CONFIG=/etc/hydra/queue-runner.toml" ];
          };
        });
    };
}
