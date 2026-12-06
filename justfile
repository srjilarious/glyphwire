alias t := test
alias b := build
# alias bwin := build_win
# alias d := docs

# docs :
#   zig build docs

# Repeatable Linux build: verify the pinned Zig, prime the cache, then `zig build {{ARGS}}`
bootstrap *ARGS:
    ./scripts/bootstrap-linux.sh {{ARGS}}

test *OPTS:
    zig build tests -- {{OPTS}}

build EX *OPTS:
    zig build {{EX}} {{OPTS}}

# Where `install` puts things: `just prefix=/opt/gw install`.
prefix := env("PREFIX", "/usr/local")

# Install everything under `prefix`, or only the named programs
# (`just install gw-ls zoe`), which copies just their binaries. Either way
# each file is replaced rather than written into, so a program that is
# running right now (the host, gw-shell) can be updated from inside
# glyphwire.
install *PROGRAMS:
    #!/usr/bin/env bash
    set -euo pipefail
    zig build install-local -Doptimize=ReleaseSafe --prefix zig-out/stage
    if [ -z "{{PROGRAMS}}" ]; then
        # --remove-destination for the same reason: a running binary
        # can't be written into, but it can be replaced.
        sudo cp -r --remove-destination zig-out/stage/. "{{prefix}}/"
        exit 0
    fi
    for p in {{PROGRAMS}}; do
        if [ ! -f "zig-out/stage/bin/$p" ]; then
            echo "error: no installed program named '$p' (see zig-out/stage/bin)" >&2
            exit 1
        fi
    done
    for p in {{PROGRAMS}}; do
        sudo install -Dm755 "zig-out/stage/bin/$p" "{{prefix}}/bin/$p"
        echo "installed {{prefix}}/bin/$p"
    done

# build_win EX *OPTS:
# 	zig build -Dtarget=x86_64-windows {{EX}} {{OPTS}}
