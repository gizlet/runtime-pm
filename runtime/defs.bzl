"""Bazel build rules for io.gizlet.runtime-pm."""

load("@gizlet_os//devops/bazel/krun:defs.bzl", "KRUN_ATTRS", "krun_action")

_ENV = {"LC_ALL": "C", "SOURCE_DATE_EPOCH": "1795325029", "TZ": "UTC"}
_MUSL_TRIPLE = "aarch64-unknown-linux-musl"

def _pm_binary_impl(ctx):
    toolchain = ctx.toolchains["@rules_rust//rust:toolchain_type"]
    out = ctx.actions.declare_file(ctx.attr.name)

    vendor_configs = [f for f in ctx.files.crates if f.basename == "cargo-sources.toml"]
    if len(vendor_configs) != 1:
        fail("Expected one cargo-sources.toml in crates, found %s" % vendor_configs)
    crates_root = vendor_configs[0].dirname

    marker = "/lib/rustlib/%s/" % _MUSL_TRIPLE
    std_roots = [f.path.split(marker)[0] for f in ctx.files.target_std if marker in f.path]
    if not std_roots:
        fail("target_std has no %s library" % _MUSL_TRIPLE)

    script = ctx.actions.declare_file(ctx.attr.name + ".cargo.sh")
    ctx.actions.write(
        script,
        """\
#!/bin/sh
set -eu
EXECROOT=$PWD
scratch=$(mktemp -d "${{TMPDIR:-/tmp}}/pm-cargo.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
export CARGO_HOME="$scratch/home"
export CARGO_TARGET_DIR="$scratch/target"
export RUSTC="$EXECROOT/{rustc}"
export RUSTDOC=/nonexistent
export CARGO_INCREMENTAL=0

mkdir -p "$scratch/sysroot/lib/rustlib"
for dir in "$EXECROOT/{sysroot}"/lib/rustlib/*; do
    ln -s "$dir" "$scratch/sysroot/lib/rustlib/"
done
ln -s "$EXECROOT/{std_root}/lib/rustlib/{triple}" "$scratch/sysroot/lib/rustlib/{triple}"

export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="$EXECROOT/{linker}"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="--sysroot=$scratch/sysroot -C linker-flavor=ld.lld -C link-self-contained=yes --remap-path-prefix=$scratch/src=. --remap-path-prefix=$EXECROOT=."

mkdir -p "$scratch/src/.cargo"
cp "$EXECROOT/{manifest}" "$scratch/src/Cargo.toml"
cp "$EXECROOT/{lock}" "$scratch/src/Cargo.lock"
chmod u+w "$scratch/src/Cargo.lock"
ln -s "$EXECROOT/src" "$scratch/src/src"
cat > "$scratch/src/.cargo/config.toml" <<EOF
[source.crates-io]
replace-with = "vendored"

[source.vendored]
directory = "$EXECROOT/{crates_root}/vendor"

[net]
offline = true
EOF

cd "$scratch/src"
"$EXECROOT/{cargo}" build --locked --offline --release --quiet --bin pm --target {triple}
cp "$CARGO_TARGET_DIR/{triple}/release/pm" "$EXECROOT/{out}"
""".format(
            rustc = toolchain.rustc.path,
            cargo = toolchain.cargo.path,
            linker = toolchain.linker.path,
            sysroot = toolchain.sysroot,
            std_root = std_roots[0],
            triple = _MUSL_TRIPLE,
            manifest = ctx.file.manifest.path,
            lock = ctx.file.lock.path,
            crates_root = crates_root,
            out = out.path,
        ),
        is_executable = True,
    )
    ctx.actions.run(
        executable = script,
        inputs = depset(
            [ctx.file.manifest, ctx.file.lock, toolchain.linker] + ctx.files.srcs + ctx.files.crates + ctx.files.target_std,
            transitive = [toolchain.all_files],
        ),
        outputs = [out],
        mnemonic = "CargoMusl",
        progress_message = "Building static aarch64-unknown-linux-musl pm binary",
        env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"},
    )
    return [DefaultInfo(files = depset([out]), executable = out)]

pm_binary = rule(
    implementation = _pm_binary_impl,
    attrs = {
        "manifest": attr.label(mandatory = True, allow_single_file = ["Cargo.toml"]),
        "lock": attr.label(mandatory = True, allow_single_file = ["Cargo.lock"]),
        "srcs": attr.label_list(mandatory = True, allow_files = True),
        "crates": attr.label(mandatory = True),
        "target_std": attr.label(mandatory = True, allow_files = True),
    },
    toolchains = ["@rules_rust//rust:toolchain_type"],
    executable = True,
    doc = "Cross-compiles the static aarch64-unknown-linux-musl pm runner using rules_rust and vendored crates.",
)

def _pm_gptokeyb2_impl(ctx):
    out = ctx.outputs.out
    license_out = ctx.outputs.license_out
    krun_action(
        ctx,
        root_disk = ctx.file.root,
        inputs = {
            ctx.file._script: "gptokeyb2.sh",
            ctx.file.source: "source.tar.gz",
            ctx.file.patch: "gptokeyb2-uinput-sock.patch",
            ctx.file._mouse_patch: "gptokeyb2-legacy-mouse.patch",
        },
        outputs = [out, license_out],
        command = ["/bin/sh", "/in/gptokeyb2.sh", out.basename, license_out.basename],
        env = _ENV,
        cpus = 4,
        mem = 4096,
        mnemonic = "Gptokeyb2",
        progress_message = "Building gptokeyb2 and libinterpose.aarch64.so in build VM",
    )
    return [
        DefaultInfo(files = depset([out])),
        OutputGroupInfo(license = depset([license_out])),
    ]

pm_gptokeyb2 = rule(
    implementation = _pm_gptokeyb2_impl,
    attrs = KRUN_ATTRS | {
        "out": attr.output(mandatory = True),
        "license_out": attr.output(mandatory = True),
        "root": attr.label(mandatory = True, allow_single_file = True, cfg = "exec"),
        "source": attr.label(mandatory = True, allow_single_file = True),
        "patch": attr.label(mandatory = True, allow_single_file = True),
        "_mouse_patch": attr.label(default = ":gptokeyb2-legacy-mouse.patch", allow_single_file = True),
        "_script": attr.label(default = ":gptokeyb2.sh", allow_single_file = True),
    },
)

def _pm_gl4es_impl(ctx):
    out = ctx.outputs.out
    license_out = ctx.outputs.license_out
    krun_action(
        ctx,
        root_disk = ctx.file.root,
        inputs = {
            ctx.file._script: "gl4es.sh",
            ctx.file.source: "source.tar.gz",
        },
        outputs = [out, license_out],
        command = ["/bin/sh", "/in/gl4es.sh", out.basename, license_out.basename],
        env = _ENV,
        cpus = 4,
        mem = 4096,
        mnemonic = "Gl4es",
        progress_message = "Building gl4es libGL.so.1 in build VM",
    )
    return [
        DefaultInfo(files = depset([out])),
        OutputGroupInfo(license = depset([license_out])),
    ]

pm_gl4es = rule(
    implementation = _pm_gl4es_impl,
    attrs = KRUN_ATTRS | {
        "out": attr.output(mandatory = True),
        "license_out": attr.output(mandatory = True),
        "root": attr.label(mandatory = True, allow_single_file = True, cfg = "exec"),
        "source": attr.label(mandatory = True, allow_single_file = True),
        "_script": attr.label(default = ":gl4es.sh", allow_single_file = True),
    },
)

def _pm_cow_impl(ctx):
    out = ctx.outputs.out
    krun_action(
        ctx,
        root_disk = ctx.file.root,
        inputs = {
            ctx.file._script: "pm_cow.sh",
            ctx.file.src: "pm_cow.c",
        },
        outputs = [out],
        command = ["/bin/sh", "/in/pm_cow.sh", out.basename],
        env = _ENV,
        cpus = 2,
        mem = 2048,
        mnemonic = "PmCow",
        progress_message = "Building libpm_cow.so in build VM",
    )
    return [DefaultInfo(files = depset([out]))]

pm_cow = rule(
    implementation = _pm_cow_impl,
    attrs = KRUN_ATTRS | {
        "out": attr.output(mandatory = True),
        "root": attr.label(mandatory = True, allow_single_file = True, cfg = "exec"),
        "src": attr.label(mandatory = True, allow_single_file = True),
        "_script": attr.label(default = ":pm_cow.sh", allow_single_file = True),
    },
)

def _pm_runtime_impl(ctx):
    out = ctx.outputs.out
    meta_out = ctx.outputs.meta_out
    inputs = {
        ctx.file._script: "runtime.sh",
        ctx.file.pm: "pm",
        ctx.file.pm_cow: "libpm_cow.so",
        ctx.file.gptokeyb2: "gptokeyb2.tar.gz",
        ctx.file.gptokeyb2_license: "licenses/gptokeyb2-GPL-2.0.txt",
        ctx.file.gl4es: "gl4es.tar.gz",
        ctx.file.gl4es_license: "licenses/gl4es-MIT.txt",
        ctx.file.license: "licenses/io.gizlet.runtime-pm-MIT.txt",
    }
    for deb in ctx.files.debs:
        inputs[deb] = "debs/" + deb.basename
    for f in ctx.files.overlay:
        inputs[f] = f.short_path
    krun_action(
        ctx,
        root_disk = ctx.file.root,
        inputs = inputs,
        outputs = [out, meta_out],
        command = ["/bin/sh", "/in/runtime.sh", out.basename, meta_out.basename],
        env = _ENV,
        cpus = 4,
        mem = 4096,
        mnemonic = "PmRuntime",
        progress_message = "Assembling io.gizlet.runtime-pm runtime.sqfs",
    )
    return [
        DefaultInfo(files = depset([out, meta_out])),
        OutputGroupInfo(meta = depset([meta_out])),
    ]

pm_runtime = rule(
    implementation = _pm_runtime_impl,
    attrs = KRUN_ATTRS | {
        "out": attr.output(mandatory = True),
        "meta_out": attr.output(mandatory = True),
        "root": attr.label(mandatory = True, allow_single_file = True, cfg = "exec"),
        "debs": attr.label(mandatory = True, allow_files = [".deb"]),
        "pm": attr.label(mandatory = True, allow_single_file = True),
        "pm_cow": attr.label(mandatory = True, allow_single_file = True),
        "gptokeyb2": attr.label(mandatory = True, allow_single_file = True),
        "gptokeyb2_license": attr.label(mandatory = True, allow_single_file = True),
        "gl4es": attr.label(mandatory = True, allow_single_file = True),
        "gl4es_license": attr.label(mandatory = True, allow_single_file = True),
        "overlay": attr.label_list(mandatory = True, allow_files = True),
        "license": attr.label(mandatory = True, allow_single_file = True),
        "_script": attr.label(default = ":runtime.sh", allow_single_file = True),
    },
)

def _pm_rt1_fixture_impl(ctx):
    out = ctx.outputs.out
    inputs = {ctx.file._script: "rt1.sh"}
    for deb in ctx.files.debs:
        inputs[deb] = "debs/" + deb.basename
    krun_action(
        ctx,
        root_disk = ctx.file.root,
        inputs = inputs,
        outputs = [out],
        command = ["/bin/sh", "/in/rt1.sh", out.basename],
        env = _ENV,
        cpus = 4,
        mem = 4096,
        mnemonic = "Rt1Fixture",
        progress_message = "Building pinned forky Runtime 1 smoke fixture",
    )
    return [DefaultInfo(files = depset([out]))]

pm_rt1_fixture = rule(
    implementation = _pm_rt1_fixture_impl,
    attrs = KRUN_ATTRS | {
        "out": attr.output(mandatory = True),
        "root": attr.label(mandatory = True, allow_single_file = True, cfg = "exec"),
        "debs": attr.label(mandatory = True, allow_files = [".deb"]),
        "_script": attr.label(default = ":rt1.sh", allow_single_file = True),
    },
)

def _quote(value):
    return "'" + value.replace("'", "'\\''") + "'"

def _guest_path(short_path):
    return "/in/" + ("external/" + short_path[3:] if short_path.startswith("../") else short_path)

def _pm_vm_test_impl(ctx):
    files = [ctx.file.src] + ctx.files.data
    paths = {f.short_path: _guest_path(f.short_path) for f in files}
    targets = [ctx.attr.src] + ctx.attr.data
    args = []
    for arg in ctx.attr.guest_args:
        expanded = ctx.expand_location(arg, targets)
        args.append(paths.get(expanded, expanded))
    cmd_line = " ".join([_quote(a) for a in ["/bin/sh", paths[ctx.file.src.short_path]] + args])
    run_script = "\n".join([
        "set -u",
        "export PATH=/usr/sbin:/usr/bin:/sbin:/bin",
        "export LC_ALL=C",
        "export TZ=UTC",
        "export TEST_TMPDIR=/tmp",
        'if { [ "${KRUN_BACKEND:-}" = namespace ] || { /bin/mount -t tmpfs -o mode=1777,size=85% tmpfs /tmp && /bin/mount -t virtiofs out /out; }; } && cd /tmp; then',
        "    " + cmd_line,
        "    status=$?",
        "else",
        "    status=125",
        "fi",
        "echo $status > /in/.krun-status",
        "exit $status",
        "",
    ])
    run = ctx.actions.declare_file(ctx.label.name + ".krun-run")
    ctx.actions.write(run, run_script)
    manifest = ctx.actions.declare_file(ctx.label.name + ".krun-inputs")
    entries = [(run, ".krun-run")] + [(f, paths[f.short_path][len("/in/"):]) for f in files]
    ctx.actions.write(manifest, "".join(["%s\t%s\n" % (f.short_path, dest) for f, dest in entries]))
    entry_cmd = [
        "/bin/sh",
        "-c",
        "{ [ -e /in/.krun-run ] || /bin/mount -t virtiofs in /in; } && exec /bin/sh /in/.krun-run",
    ]
    launcher = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.write(
        launcher,
        "\n".join([
            "#!/bin/sh",
            "exec " + " ".join([_quote(arg) for arg in [
                ctx.executable._krun_vm.short_path,
                "--krunfw",
                ctx.file._krunfw.short_path,
                "--root-disk",
                ctx.file.root.short_path,
                "--cpus",
                str(ctx.attr.cpus),
                "--mem",
                str(ctx.attr.mem),
                "--inputs",
                manifest.short_path,
            ]]) + ' --outputs "$TEST_TMPDIR" -- ' + " ".join([_quote(arg) for arg in entry_cmd]),
            "",
        ]),
        is_executable = True,
    )
    runfiles = ctx.runfiles(files = files + [run, manifest, ctx.file.root, ctx.file._krunfw]).merge(
        ctx.attr._krun_vm[DefaultInfo].default_runfiles,
    )
    return [
        DefaultInfo(executable = launcher, runfiles = runfiles),
        testing.ExecutionInfo({"no-remote": "1", "no-sandbox": "1"}),
    ]

pm_vm_test = rule(
    implementation = _pm_vm_test_impl,
    attrs = KRUN_ATTRS | {
        "src": attr.label(mandatory = True, allow_single_file = [".sh"]),
        "guest_args": attr.string_list(),
        "data": attr.label_list(allow_files = True),
        "root": attr.label(mandatory = True, allow_single_file = True, cfg = "exec"),
        "cpus": attr.int(default = 4),
        "mem": attr.int(default = 4096),
    },
    test = True,
    doc = "Runs a shell test inside the build VM (libkrun on macOS, Linux namespaces on ARM64 Linux).",
)
