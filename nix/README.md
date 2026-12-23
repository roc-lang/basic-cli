# Using a published basic-cli release with Nix

`nix build .` and `nix build .#platform` unpack the published platform release, and `nix build .#bundle` fetches its original `.tar.zst` archive. Both use the URL and SHA-256 in [`release.json`](release.json) without rebuilding this checkout's Rust hosts. The archive includes every supported platform target.

Because the platform imports the `roc-lang/http` package, `release.json` pins that archive as well so consumers can build inside the Nix sandbox without network access. `platform.dependencyReplacements` provides the `--replace-dep` flags, and `platform.compiler` provides the Roc compiler tested with those packages.

## Downstream application

Create `flake.nix` in your application directory:

```nix
{
  inputs.basic-cli.url = "github:roc-lang/basic-cli";

  outputs = { basic-cli, ... }:
    let
      system = "x86_64-linux";
      pkgs = basic-cli.inputs.nixpkgs.legacyPackages.${system};
      platform = basic-cli.packages.${system}.platform;
    in {
      packages.${system}.default = pkgs.runCommand "hello" {
        nativeBuildInputs = [ platform.compiler ];
      } ''
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME" "$out/bin"
        cp ${pkgs.replaceVars ./main.roc {
          platformUrl = platform.release.url;
        }} main.roc
        roc build main.roc --output=hello \
          --replace-dep '${platform.release.url}' ${platform}/main.roc \
          ${platform.dependencyReplacements} || test "$?" -eq 2
        ./hello
        cp hello "$out/bin/hello"
      '';
    };
}
```

Create `main.roc` as a template whose `@platformUrl@` placeholder Nix substitutes:

```roc
app [main!] { pf: platform "@platformUrl@" }

import pf.Stdout

main! = |_args| Stdout.line!("Hello from basic-cli!")
```

Run `nix build` and then `./result/bin/hello`. Commit `flake.lock` to pin `basic-cli` and its inputs. On other hosts, set `system` to `aarch64-linux` or `aarch64-darwin`; Intel macOS uses `x86_64-darwin` with `basic-cli.inputs.nixpkgs-x86-darwin` for `pkgs`.

The `--replace-dep` flags swap the published URLs for unpacked Nix store paths (Roc platform headers do not accept bare absolute store paths). The build script accepts Roc exit code `2` because older platform releases can compile with warnings; running and copying the resulting binary verifies it works.

The repository's `checks.consumer` check builds and runs this same workflow using [`consumer.roc`](consumer.roc). Run `nix flake check` locally to test it; CI runs it on Linux and macOS.

## Updating the release

The `Release` workflow updates `nix/release.json` in its follow-up PR alongside the checked-in examples. To update it manually, install Python, GNU `tar`, and `zstd`, then run:

```sh
python3 scripts/update_nix_release.py --version VERSION --url RELEASE_BUNDLE_URL
nix flake check
```

The updater hashes the published bundle and the direct package URLs declared in that bundle's `main.roc`. It also writes `compiler` in `release.json` from the devshell nightly in `flake.nix`; pass `--compiler` to override it. If a future dependency adds transitive package imports, extend the pins and replacement flags in [`release.nix`](release.nix) and `scripts/update_nix_release.py` before publishing.
