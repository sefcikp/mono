# Custom Boehm GC back-pointer tracing build

Branch `custom/6000.0-mbe` = upstream `unity-6000.0-mbe` + a small patch set used to trace why a managed
object stays alive (leak tracing).

## What the customization does

* `external/bdwgc` (fork branch `custom/6000.0-mbe`): while a traced object is set, marking records
  `dest -> source` back pointers into a preallocated, insert-only hash table (`ghashtable.c`; preallocated
  because collection runs while the world is stopped, where taking a lock such as the malloc heap lock can deadlock).
  Thread stack segments pushed in `GC_push_all_stacks` are recorded to classify thread-stack roots
  (`GC_REFD_FROM_ROOT_THREAD_STACK_CUSTOM`, placed right after `GC_REFD_FROM_ROOT`).
  Incremental GC is disabled. New API: `GC_custom_collect_and_backtrace`, `GC_custom_print_backtrace`.
  Customized regions are marked `// CUSTOM` / `// CUSTOM-END`.
* `mono/metadata/unity-liveness.c`: exports `mono_custom_trace_object_by_gc_marker(ptrflipped, buffer, buffSize)`
  (buffer = array of `{ void* address; size_t offset; enum refkind }`).
* `msvc/libgc.vcxproj`: `KEEP_BACK_PTRS=1` (Debug and Release, x64).

## Build (Windows x64, PowerShell 7)

    git clone --depth 1 --single-branch --branch custom/6000.0-mbe <fork-url> mono
    cd mono
    ./custom/build.ps1                          # Release, toolset v143
    ./custom/build.ps1 -Configuration Debug
    ./custom/build.ps1 -PlatformToolset v142   # Unity's toolset, if installed
    ./custom/build.ps1 -Vanilla                 # unmodified upstream base, for comparison

Output: `custom/out/<custom|vanilla>/<Configuration>/` with `mono-2.0-bdwgc.dll`, `.pdb` and `manifest.json`
(commits, upstream bases, msbuild properties, toolset, compiler, SDK, time, sha256).
The script refuses a dirty tree unless `-AllowDirty`. Only `external/bdwgc`, its nested `libatomic_ops` (~1 MB) and `external/corefx` (Brotli sources, ~220 MB shallow) are initialised, all with depth 1, no other submodules; no other submodule is needed.

Unity's recipe: `external/buildscripts/build_win_no_cygwin.pl` -> `build_runtime_vs.pl` runs msbuild on `msvc/mono.sln`
with `Configuration`, `Platform=x64`, `MONO_TARGET_GC=boehm`, `MONO_USE_STATIC_C_RUNTIME=true` (static CRT).
The toolset is not pinned in the repo; it is the VS2019 default (v142). The script builds the `libmono-dynamic` project
(the project that produces the DLL) with the same properties.

Deviations from Unity's recipe (also recorded in manifest.json):
* Platform toolset v143 (MSVC 14.44) and Windows SDK 10.0.26100.0 by default. Unity used VS2019 (v142, linker 14.29);
  v142 is not installed here. The CRT is still linked statically (MONO_USE_STATIC_C_RUNTIME=true).
* Only the `libmono-dynamic` project is built, not the whole `mono.sln`.

## Porting to a new Unity mono branch

1. Fetch the new `unity-*-mbe` base (depth 1) and create `custom/<branch>` from it; update `custom/upstream-base.json`.
2. In `external/bdwgc` create `custom/<branch>` from the pinned commit and cherry-pick the customization commit(s); resolve conflicts.
3. Cherry-pick the mono commit(s) (liveness export, `KEEP_BACK_PTRS`, `custom/`), point `.gitmodules` and the gitlink at the fork.
4. Run `./custom/build.ps1 -Vanilla` and `./custom/build.ps1`, compare `dumpbin /dependents` and `/exports` with the stock editor DLL.
