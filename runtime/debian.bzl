"""Debian package repositories for the bookworm build VM, forky runtime, and Runtime 1 fixture."""

load("@gizlet_os//devops/bazel/debian:repositories.bzl", "debian_packages")

def _debian_impl(module_ctx):
    debian_packages(name = "bookworm", bootstrap = True, lock = Label("//runtime:packages.lock.json"))
    debian_packages(name = "forky_runtime", lock = Label("//runtime:runtime.lock.json"))
    debian_packages(name = "forky_rt1", lock = Label("//runtime:rt1.lock.json"))
    return module_ctx.extension_metadata(reproducible = True)

debian = module_extension(implementation = _debian_impl)
