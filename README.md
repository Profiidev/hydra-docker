# hydra-docker

Hydra CI as a container image built from nixpkgs with `dockerTools`, plus a
compose file that runs it against PostgreSQL. Two variants:

| Image               | Flake output       | Login methods                          |
| ------------------- | ------------------ | -------------------------------------- |
| `hydra:latest`      | `.#image`          | Local Hydra accounts, Google, GitHub    |
| `hydra-oidc:latest` | `.#image-oidc`     | The same, plus any OIDC provider        |

`hydra-oidc` is built from [NixOS/hydra#1847][pr], which adds generic OIDC
login. Local accounts keep working there, so a single image covers both and
`hydra.conf` decides what the login page offers.

[pr]: https://github.com/NixOS/hydra/pull/1847

## Published images

`.github/workflows/release.yml` builds both variants for `linux/amd64` and
`linux/arm64` on every push to `main` and every `v*.*.*` tag, and pushes them
to GHCR:

```
ghcr.io/<owner>/<repo>/hydra
ghcr.io/<owner>/<repo>/hydra-oidc
```

Pull requests build without pushing. Each platform is pushed under a
`staging-linux-<arch>` tag, then merged into one multi-arch manifest carrying
the tags `docker/metadata-action` derives from the ref. The Nix store is
cached between runs, which matters most for `hydra-oidc` — its queue runner
and evaluator are Rust and are not always in `cache.nixos.org`.

To use a published image instead of building locally, put it in `.env`:

```sh
HYDRA_IMAGE=ghcr.io/<owner>/<repo>/hydra-oidc:latest
```

## Build and run

```sh
nix build .#image       # or .#image-oidc
docker load < result
docker compose up -d
```

Hydra is on <http://localhost:3000>, admin user `admin` / `admin` (change
`HYDRA_ADMIN_PASSWORD` in `docker-compose.yml`).

Pick the variant in `.env`:

```sh
HYDRA_IMAGE=hydra-oidc:latest
```

## Configuration

Everything in `config/` is bind-mounted over the container's defaults:

| File                | Mounted at              | Purpose                    |
| ------------------- | ----------------------- | -------------------------- |
| `config/hydra.conf` | `/etc/hydra/hydra.conf` | Hydra settings, OIDC       |
| `config/nix.conf`   | `/etc/nix/nix.conf`     | Nix settings, substituters |
| `config/machines`   | `/etc/nix/machines`     | Build machines             |

Remove a mount and the entrypoint writes a default in its place on first
start, so the image is usable with no config at all.

Environment variables: `HYDRA_DBI` and `HYDRA_DATABASE_URL` (at least one,
see below), `HYDRA_DATA`, `HYDRA_CONFIG`, `HYDRA_PORT`, `HYDRA_LISTEN_HOST`,
`HYDRA_BASE_URI`, `HYDRA_ADMIN_USER`, `HYDRA_ADMIN_PASSWORD`.

`hydra:latest` reads the database from `HYDRA_DBI`, `hydra-oidc:latest` from
`HYDRA_DATABASE_URL`. The compose file sets both, so switching images needs
no other change.

## Choosing the login method

Local accounts come from `HYDRA_ADMIN_PASSWORD` and `hydra-create-user`.
They are always available.

OIDC needs `hydra-oidc:latest` and a provider block in `config/hydra.conf`:

```
<oidc>
  <provider keycloak>
    display_name = "Keycloak"
    discovery_url = "https://sso.example.com/realms/main/.well-known/openid-configuration"
    client_id = "hydra"
    client_secret_file = "/etc/hydra/oidc-client-secret"
    # Ask the IdP for whatever scope carries the hydra_roles claim.
    # extra_scopes = "hydra"
  </provider>
</oidc>
```

Mount the secret file next to it (the commented-out line in
`docker-compose.yml`), and register `<base_uri>/oidc-callback/<provider>` as
the redirect URI with the provider. Each configured provider gets its own
"Sign in with ..." entry on the login page.

Roles come from a `hydra_roles` claim in the ID token; its values are matched
against Hydra's roles (`admin`, `restart-jobs`, `bump-to-front`, ...).
Configure the IdP to emit that claim, otherwise OIDC users get no privileges
and you still need one local admin.

For OIDC-only logins, drop `HYDRA_ADMIN_USER` and `HYDRA_ADMIN_PASSWORD`
from `docker-compose.yml` once an OIDC user holds the `admin` role.

## Notes

* The container runs as root with `build-users-group =` empty, so builds run
  as root. `sandbox = true` in `config/nix.conf` needs `privileged: true`,
  which the compose file sets. Without privileges, set `sandbox = false`.
* The `nix` volume is seeded from the image's store on first start. After
  rebuilding the image, remove it (`docker compose down -v` or
  `docker volume rm hydra-docker_nix`) so the new closure is copied in.
* Evaluator, queue runner and server share one container. If one exits the
  container restarts. Split them into separate compose services sharing the
  `nix` and `hydra` volumes if you want them supervised independently.
* `hydra-oidc:latest` writes `/etc/hydra/queue-runner.toml` on first start;
  its queue runner is a Rust service with its own config file. Mount your own
  to override it.
