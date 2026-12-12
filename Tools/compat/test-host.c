//  test-host.c
//  Runs one SwiftPM test bundle without SwiftPM, on any slice, on a Mac with no Xcode.
//
//  `swift test` does not run a Swift Testing bundle itself. It starts the toolchain's
//  `swiftpm-testing-helper` with
//
//      --test-bundle-path BINARY  [the arguments given to swift test]  BINARY
//      --testing-library swift-testing
//
//  and the helper opens the bundle, finds the `main` SwiftPM links into it, and calls that
//  with its own argument vector. Swift Testing then reads `--filter`, `--skip` and
//  `--xunit-output` out of the same vector. This file does exactly that and nothing more.
//
//  It exists because the helper cannot travel. It ships only as arm64 inside a toolchain, so
//  an x86_64 bundle has nothing to run it (the reason the gate's Intel job only ran `--help`),
//  and a Mac without that toolchain, such as a macOS 14 VM or a CI image with an older
//  Xcode, has no helper at all. Built universal by `Tools/compat/kit.py` with the deployment
//  target of the package, so it loads wherever the bundle does.
//
//  Exit status: the bundle's own, or 64 for a usage error and 70 when the bundle cannot be
//  loaded. dyld's reason for a failed load is printed, which is the point on an old release:
//  a missing symbol or library names itself.

#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
  const char *bundle = NULL;
  for (int index = 1; index + 1 < argc; index++) {
    if (strcmp(argv[index], "--test-bundle-path") == 0) {
      bundle = argv[index + 1];
    }
  }
  if (bundle == NULL) {
    fprintf(stderr, "usage: %s --test-bundle-path BINARY [ARGUMENTS] BINARY "
                    "--testing-library swift-testing\n", argv[0]);
    return 64;
  }
  void *handle = dlopen(bundle, RTLD_NOW);
  if (handle == NULL) {
    fprintf(stderr, "test-host: cannot load %s\n%s\n", bundle, dlerror());
    return 70;
  }
  int (*entry)(int, char **) = (int (*)(int, char **))dlsym(handle, "main");
  if (entry == NULL) {
    fprintf(stderr, "test-host: %s has no main: %s\n", bundle, dlerror());
    return 70;
  }
  return entry(argc, argv);
}
