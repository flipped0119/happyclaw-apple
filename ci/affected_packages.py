#!/usr/bin/env python3
"""Which SwiftPM packages' unit tests a pull request has to run.

Reads the changed paths (one per line) on stdin and prints one line:
  all          run every package (CI or tooling changed, a new package, or anything unrecognised)
  none         no package can be affected (only app, project or documentation files changed)
  <P1> <P2>..  the changed packages plus every package that depends on them, directly or not

A package depends on another through `.package(path: "../Other")` in its Package.swift. Selection is
conservative: whatever it cannot attribute to one package means `all`. Releases and nightly runs do
not use it; they always run every suite, which bounds how long a wrong selection can go unnoticed.
The pull-request workflow runs this script from the base commit, so a pull request cannot change
how its own tests are selected.

  git diff --name-only BASE...HEAD | ci/affected_packages.py [--packages-dir Packages]
  ci/affected_packages.py --self-test
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

DEP_RE = re.compile(r'\.package\(\s*path:\s*"\.\./([A-Za-z0-9_-]+)"')

# Paths that cannot change what a package's own tests do. Everything else outside Packages/ is
# treated as CI or tooling (`all`), including ci/, .github/workflows/, .github/actions/, scripts.
NO_PACKAGE_EFFECT = (
    re.compile(r"^Apps/"),
    re.compile(r"^project\.yml$"),
    re.compile(r"^Config\.[^/]*xcconfig$"),
    re.compile(r"^docs/"),
    re.compile(r"^[^/]+\.md$"),
    re.compile(r"^LICENSE$"),
    re.compile(r"^\.github/(ISSUE_TEMPLATE/|PULL_REQUEST_TEMPLATE\.md$|dependabot\.yml$)"),
)


def package_graph(packages_dir):
    """{package: set(packages it depends on)} for every directory with a Package.swift."""
    graph = {}
    if not os.path.isdir(packages_dir):
        return graph
    for name in sorted(os.listdir(packages_dir)):
        manifest = os.path.join(packages_dir, name, "Package.swift")
        if os.path.isfile(manifest):
            with open(manifest, encoding="utf-8") as f:
                graph[name] = set(DEP_RE.findall(f.read()))
    return graph


def dependents_closure(graph, changed):
    """`changed` plus every package that depends on one of them, directly or transitively."""
    reverse = {p: set() for p in graph}
    for pkg, deps in graph.items():
        for dep in deps:
            reverse.setdefault(dep, set()).add(pkg)
    result, todo = set(), list(changed)
    while todo:
        pkg = todo.pop()
        if pkg in result:
            continue
        result.add(pkg)
        todo.extend(reverse.get(pkg, ()))
    return result


def select(paths, graph):
    changed = set()
    for path in paths:
        path = path.strip()
        if not path:
            continue
        parts = path.split("/")
        if parts[0] == "Packages":
            if len(parts) < 3 or parts[1] not in graph:
                return "all"  # a new package, or a file directly under Packages/
            changed.add(parts[1])
        elif any(rule.search(path) for rule in NO_PACKAGE_EFFECT):
            continue
        else:
            return "all"
    if not changed:
        return "none"
    return " ".join(sorted(dependents_closure(graph, changed)))


def self_test():
    failures = 0

    def check(name, got, want):
        nonlocal failures
        ok = got == want
        print(("ok   " if ok else "FAIL ") + name + ("" if ok else f": got {got!r}, want {want!r}"))
        failures += 0 if ok else 1

    with tempfile.TemporaryDirectory() as tmp:
        def pkg(name, *deps):
            os.makedirs(os.path.join(tmp, name))
            with open(os.path.join(tmp, name, "Package.swift"), "w") as f:
                f.write("let package = Package(dependencies: [\n")
                for d in deps:
                    f.write(f'    .package(path: "../{d}"),\n')
                f.write("])\n")
        pkg("Kit")
        pkg("Core", "Kit")
        pkg("Voice", "Kit")
        pkg("Design", "Core")
        pkg("Features", "Kit", "Core", "Design", "Voice")
        g = package_graph(tmp)

        check("the manifest parser reads path dependencies", g["Features"], {"Kit", "Core", "Design", "Voice"})
        check("a leaf change runs only that package", select(["Packages/Features/Sources/A.swift"], g), "Features")
        # The workflow lists changes with `git diff --name-only --no-renames`, which prints a moved
        # file's old and new path: the package it left must run too.
        if shutil.which("git"):
            repo = os.path.join(tmp, "repo")
            os.makedirs(os.path.join(repo, "Packages/Core/Sources"))
            os.makedirs(os.path.join(repo, "Apps"))
            env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid",
                       GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.invalid", GIT_CONFIG_GLOBAL=os.devnull)

            def git(*a):
                return subprocess.run(["git", "-C", repo, "-c", "user.useConfigOnly=false", *a], env=env,
                                      check=True, capture_output=True, text=True).stdout
            git("init", "-q")
            with open(os.path.join(repo, "Packages/Core/Sources/A.swift"), "w") as f:
                f.write("struct A { let value = 1 }\n" * 20)
            git("add", "-A")
            git("commit", "-qm", "base")
            os.makedirs(os.path.join(repo, "Packages/Features/Sources"))
            git("mv", "Packages/Core/Sources/A.swift", "Packages/Features/Sources/A.swift")
            git("commit", "-qm", "move")
            moved = git("diff", "--name-only", "--no-renames", "HEAD~1...HEAD").splitlines()
            check("a file moved between packages runs both and their dependents", select(moved, g),
                  "Core Design Features")
            git("mv", "Packages/Features/Sources/A.swift", "Apps/A.swift")
            git("commit", "-qm", "out")
            out = git("diff", "--name-only", "--no-renames", "HEAD~1...HEAD").splitlines()
            check("a file moved out of a package still runs that package", select(out, g), "Features")
        check("a mid-level change runs its dependents transitively",
              select(["Packages/Core/Sources/X.swift"], g), "Core Design Features")
        check("the bottom package runs everything that depends on it",
              select(["Packages/Kit/Tests/KitTests/T.swift"], g), "Core Design Features Kit Voice")
        check("several packages combine", select(["Packages/Voice/a.swift", "Packages/Design/b.swift"], g), "Design Features Voice")
        check("a Package.swift edit counts as that package", select(["Packages/Voice/Package.swift"], g), "Features Voice")
        check("app, project and docs changes affect no package",
              select(["Apps/iOS/Sources/App.swift", "project.yml", "docs/x.md", "README.md", "Config.defaults.xcconfig"], g), "none")
        check("CI changes run everything", select(["ci/run_all_tests.sh"], g), "all")
        check("workflow changes run everything", select([".github/workflows/ios-ci.yml"], g), "all")
        check("a new package runs everything", select(["Packages/NewPkg/Sources/A.swift"], g), "all")
        check("a file directly under Packages runs everything", select(["Packages/README.md"], g), "all")
        check("unknown top-level paths run everything", select(["scripts/tool.sh"], g), "all")
        check("an empty diff affects nothing", select(["", "  "], g), "none")
        check("a package change plus a CI change runs everything",
              select(["Packages/Kit/a.swift", "ci/x.sh"], g), "all")
        check("no packages directory: package paths run everything", select(["Packages/Kit/a.swift"], {}), "all")

    print("affected_packages.py self-test " + ("passed" if failures == 0 else f"failed ({failures})"))
    return 1 if failures else 0


def main():
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--packages-dir", default="Packages")
    args = parser.parse_args()
    print(select(sys.stdin.read().splitlines(), package_graph(args.packages_dir)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
