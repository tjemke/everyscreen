# The newest NixOS release, tested next to flake.lock's nixpkgs.
newest := "26.11"

# Every check, on flake.lock's nixpkgs and on the newest release.
[doc("all checks, both releases")]
test: (eval "lock") (eval newest) (vm "lock") (vm newest)

# The checks without a VM, in seconds. `release` is "lock" or a NixOS
# release such as 26.11.
[doc("checks without a VM")]
eval release="lock": (_build "eval" release)

# The VM test. Needs Nix's sandbox, and KVM to be quick.
[doc("the VM test")]
vm release="lock": _sandbox (_build "vm" release)

# The test refuses to run outside the sandbox, but only after everything is
# built.
_sandbox:
    @[ "$(nix config show sandbox)" = true ] || { \
      echo "the VM test needs Nix's sandbox (sandbox = true in nix.conf)" >&2; \
      exit 1; }
    @[ -e /dev/kvm ] || \
      echo "warning: no /dev/kvm; emulating the CPU can take an hour" >&2

# Builds without -L, which would stream every build log, then prints the
# results from the check's log: how many passed, and every other result line.
# `path:.` sees files git doesn't track yet. A release follows its branch.
_build check release:
    #!/usr/bin/env bash
    set -uo pipefail
    target=(path:.#checks.x86_64-linux.{{ check }})
    label="{{ check }} on {{ release }}"
    if [ {{ release }} != lock ]; then
      # Resolve the release's branches into a lock file of its own. With
      # --override-input, every nix command would print how its inputs
      # differ from flake.lock's.
      tmp=$(mktemp -d)
      trap 'rm -rf "$tmp"' EXIT
      if ! err=$(nix flake lock path:. --output-lock-file "$tmp/flake.lock" \
        --override-input nixpkgs github:NixOS/nixpkgs/nixos-{{ release }} \
        --override-input home-manager \
        github:nix-community/home-manager/release-{{ release }} 2>&1); then
        echo "$err" >&2
        exit 1
      fi
      target+=(--reference-lock-file "$tmp/flake.lock")
      label+=" ($(LOCK=$tmp/flake.lock nix eval --impure --raw --expr 'let
          lock = builtins.readFile (builtins.getEnv "LOCK");
          nodes = (builtins.fromJSON lock).nodes;
          rev = i: builtins.substring 0 7 nodes.${i}.locked.rev;
        in "nixpkgs ${rev "nixpkgs"}, home-manager ${rev "home-manager"}"'))"
    fi
    nix build --no-link "${target[@]}"
    status=$?
    # Also there when the check failed, or was built in an earlier run. When a
    # dependency failed instead, nix has printed the end of its log above.
    if log=$(nix log "${target[@]}" 2>/dev/null); then
      # The VM test prints each check as it runs and again in its summary;
      # take the summary when it got that far.
      results=$log
      if grep -q '^===== SUMMARY =====$' <<<"$log"; then
        results=$(sed -n '/^===== SUMMARY =====$/,$p' <<<"$log")
      fi
      passed=$(grep -c '^PASS' <<<"$results")
      echo "== $label: $passed passed"
      grep '^kernel:' <<<"$log"
      # Each other result, with the indented lines that explain it.
      awk '/^(FAIL|XFAIL|note:)/ { keep = 1; print; next }
           keep && /^    / { print; next }
           { keep = 0 }' <<<"$results"
    fi
    [ "$status" = 0 ] || echo "everything: nix log ${target[*]}" >&2
    exit "$status"
