"""Pinned upstream source archives (from upstream.env) and Cargo crate vendor."""

load("@gizlet_os//devops/bazel/cargo:repositories.bzl", "vendored_crates")

def _parse_env(text):
    values = {}
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        values[key.strip()] = val.strip()
    return values

def _upstream_archives_impl(ctx):
    env = _parse_env(ctx.read(ctx.attr.env))
    downloads = [
        ctx.download(
            url = env["GPTOKEYB2_URL"],
            output = "gptokeyb2.tar.gz",
            sha256 = env["GPTOKEYB2_SHA256"],
            block = False,
        ),
        ctx.download(
            url = env["GL4ES_URL"],
            output = "gl4es.tar.gz",
            sha256 = env["GL4ES_SHA256"],
            block = False,
        ),
    ]
    for dl in downloads:
        dl.wait()
    ctx.file("BUILD.bazel", 'exports_files(["gptokeyb2.tar.gz", "gl4es.tar.gz"], visibility = ["//visibility:public"])\n')

_upstream_archives = repository_rule(
    implementation = _upstream_archives_impl,
    attrs = {
        "env": attr.label(mandatory = True, allow_single_file = True),
    },
    doc = "Downloads SHA-256 verified gptokeyb2 and gl4es archives named in upstream.env.",
)

def _upstream_impl(module_ctx):
    _upstream_archives(name = "upstream_archives", env = Label("//:upstream.env"))
    vendored_crates(name = "pm_crates", lock = Label("//:Cargo.lock"))
    return module_ctx.extension_metadata(reproducible = True)

upstream = module_extension(
    implementation = _upstream_impl,
    doc = "Provides pinned upstream archives and vendored Cargo crates for io.gizlet.runtime-pm.",
)
