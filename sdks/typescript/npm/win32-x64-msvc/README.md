# @tevm/guillotine-win32-x64-msvc

**Windows MSVC binaries are unpublished.** The parent package lists this
target as an optional dependency, but the vendored Windows build currently
requires the GNU Rust ABI.

On Windows, install `@tevm/guillotine` inside a WSL2 Linux distribution with
glibc 2.28 or later and the system libunwind runtime. Keep optional dependencies
enabled so the package manager can install the matching Linux binaries.
