"""Opt-in descriptions for JVM packaging aspects."""

load("@bazel_features//:features.bzl", "bazel_features")
load("@rules_java//java:defs.bzl", "JavaInfo")
load("@rules_runfiles_group//runfiles_group:describe.bzl", "describe")
load("//kotlin/internal:defs.bzl", "KtJvmInfo")

def _stdlib_entries(deps):
    # Match the toolchain's direct class jars. Naming each collection for its
    # dependency also unifies it with an explicit import of that same target.
    return [describe.entry(
        name = dep.label,
        content = depset([out.class_jar for out in dep[JavaInfo].java_outputs]),
        kind = "third_party",
        rank = describe.RANK_SHARED_DEPS,
        merge_affinity = "rules_java",
    ) for dep in deps]

def _stdlib(_target, ctx):
    return describe.node(add = _stdlib_entries(ctx.rule.attr.jvm_runtime), merge_from = [])

stdlib_describer = describe.make_describer_rule(describe = _stdlib)

def _entry(dep, content):
    return describe.entry(name = dep.label, content = content, merge_affinity = "rules_java")

def _files(jars):
    return {f: True for f in jars.to_list()}

def _without(jars, excluded):
    if not excluded:
        return jars
    return depset([f for f in jars.to_list() if f not in excluded])

def _missing_runtime_jars(dep):
    runfiles = dep[DefaultInfo].default_runfiles
    return _without(dep[JavaInfo].transitive_runtime_jars, _files(runfiles.files) if runfiles else {})

def _jar_entries(label, jars, supplemental = False):
    # A wrapper may forward the same generated jar via another branch.
    # Preserve the producing label so those contributions meet in one group.
    by_owner = {}
    for jar in jars.to_list():
        owner = jar.owner if not jar.is_source and jar.owner else label
        by_owner.setdefault(owner, []).append(jar)
    return [describe.entry(
        name = owner,
        content = depset(files),
        # A supplement to a foreign dependency must not replace its affinity.
        merge_affinity = "" if supplemental and owner == label else "rules_java",
    ) for owner, files in by_owner.items()]

def _runfiles_subset(source, dest):
    if source == None:
        return True
    if dest == None:
        return False
    for field in ["files", "symlinks", "root_symlinks", "empty_filenames"]:
        subset = getattr(source, field)
        if not subset:
            continue
        whole = getattr(dest, field)
        if field in ["symlinks", "root_symlinks"]:
            keys = {(v.path, v.target_file): True for v in whole.to_list()}
            if any([(v.path, v.target_file) not in keys for v in subset.to_list()]):
                return False
        else:
            keys = _files(whole)
            if any([v not in keys for v in subset.to_list()]):
                return False
    return True

def _edge_specs(target, ctx, entries, imported, forwarding):
    attrs = ctx.rule.attr
    data = {d.label: d for d in getattr(attrs, "data", [])}
    ordinary = {}
    projections = {}
    for name in attrs._runfiles_group_attrs:
        if name == "data" or (forwarding and name == "associates"):
            continue
        dest = projections if name == "associates" or (imported and name in ["exports", "runtime_deps"]) else ordinary
        for dep in getattr(attrs, name, []):
            dest[dep.label] = dep
    active = not imported and not forwarding
    stdlibs = _files(attrs._kt_toolchain[platform_common.ToolchainInfo].jvm_stdlibs.transitive_runtime_jars) if active else {}

    if imported:
        # Imports have no toolchain. A projected compiled edge still includes
        # the child's implicit jars. Give them their toolchain group identity.
        runtime = {}
        for dep in projections.values():
            if KtJvmInfo in dep:
                for lib in getattr(dep[KtJvmInfo], "implicit_runtime", []):
                    runtime[lib.label] = lib
        entries.extend(_stdlib_entries(runtime.values()))
        stdlibs = {out.class_jar: True for lib in runtime.values() for out in lib[JavaInfo].java_outputs}

    # Classpath-only and data projections are needed only when forwarding a
    # child's ordinary groups would introduce something the parent excludes.
    parent_jars = None
    forward_data = {}
    data_jars = {}
    foreign_data = {}
    for label, dep in data.items():
        default = dep[DefaultInfo]
        executable = default.files_to_run.executable
        if JavaInfo not in dep and not executable:
            # A foreign library may describe its language's dependency view,
            # which is not necessarily the files Kotlin installs as data.
            continue

        # An executable's groups cover its default runfiles. Usually its only
        # output is its launcher, so avoid walking the entire runfiles tree.
        if executable and default.files.to_list() == [executable]:
            forward_data[label] = True
            continue

        owned = _files(default.default_runfiles.files) if default.default_runfiles else {}
        if JavaInfo in dep and not executable:
            runtime = _files(dep[JavaInfo].transitive_runtime_jars)
            if label not in ordinary and label not in projections:
                # A data-only edge may exclude some of the child's classpath.
                if parent_jars == None:
                    parent_jars = _files(target[JavaInfo].transitive_runtime_jars)
                available = _files(default.files)
                if any([f not in owned and f not in available and f not in parent_jars for f in runtime]):
                    continue

                # A foreign JVM describer may cover only default runfiles.
                # Its output jar can still be installed by the data edge.
                if KtJvmInfo not in dep:
                    foreign_data[label] = True
                    for jar in available:
                        if jar in runtime and jar not in owned and jar not in parent_jars:
                            data_jars.setdefault(jar, {})[label] = True
            owned.update(runtime)

        # The combined classpath and data edges can forward the dependency
        # once. Add only outputs outside the forwarded view, such as jdeps.
        forward_data[label] = True
        extra = _without(default.files, owned)
        if extra:
            # A foreign group may already have its own merge affinity.
            entries.append(_entry(dep, extra) if KtJvmInfo in dep and not executable else describe.entry(name = label, content = extra))

    if data_jars:
        # Prefer an existing claim from a sibling (including a raw output
        # or filegroup). Otherwise supplement just one forwarding label.
        for label, dep in data.items():
            for f in dep[DefaultInfo].files.to_list():
                if f in data_jars and label not in data_jars[f]:
                    data_jars.pop(f)
        if data_jars and (ordinary or len(data) > 1):
            # A sibling can also carry the jar in runfiles alone.
            inherited = [dep[DefaultInfo].default_runfiles for dep in ordinary.values() + data.values()]
            for f in depset(transitive = [rf.files for rf in inherited if rf]).to_list():
                data_jars.pop(f, None)
        for jar, labels in data_jars.items():
            entries.append(describe.entry(name = min(labels.keys()), content = depset([jar])))

    def data_edge(c, dep):
        # The ordinary edge already covers the classpath and default runfiles.
        # Any additional files-to-build were added above, even for opaque deps.
        if dep.label in ordinary and dep.label in forward_data:
            return None
        default = dep[DefaultInfo]

        # For an opaque Java data dependency the outputs were already
        # accounted for above. Only its default runfiles remain to merge.
        parts = [] if dep.label in foreign_data else [default.files]
        if default.default_runfiles != None:
            parts.append(default.default_runfiles)
        if dep.label in projections or dep.label in ordinary:
            parts.append(_without(dep[JavaInfo].transitive_runtime_jars, stdlibs))
        return _entry(dep, describe.union(c, parts))

    def described_data(c, dep):
        if dep.label in ordinary:
            return None
        return "forward" if dep.label in forward_data else data_edge(c, dep)

    # When projecting a compiled Kotlin closure, use the original owner of
    # each generated jar so nested diamonds still agree on jar ownership.
    projected = {}
    forward_classpaths = {}
    for label, dep in projections.items():
        if label in data or label in ordinary:
            continue

        # Forward a foreign Java library only if its default runfiles also
        # cover its classpath. Otherwise project just its runtime jars.
        if KtJvmInfo not in dep and (dep[DefaultInfo].files_to_run.executable or _missing_runtime_jars(dep)):
            continue
        if _runfiles_subset(dep[DefaultInfo].default_runfiles, target[DefaultInfo].default_runfiles):
            forward_classpaths[label] = True
            continue
        if KtJvmInfo not in dep or not hasattr(dep[KtJvmInfo], "implicit_runtime"):
            continue
        projected[label] = True
        entries.extend(_jar_entries(label, _without(dep[JavaInfo].transitive_runtime_jars, stdlibs)))

    def classpath(_c, dep):
        if dep.label in data or dep.label in ordinary or dep.label in projected:
            return None
        return _entry(dep, _without(dep[JavaInfo].transitive_runtime_jars, stdlibs))

    def described_classpath(c, dep):
        if dep.label in forward_classpaths:
            return "forward"
        return classpath(c, dep)

    # Build the exclusion index once, only if a foreign edge needs it.
    sibling_index = []

    def kotlin_sibling_inputs():
        if sibling_index:
            return sibling_index[0]
        excluded = dict(stdlibs)
        links = {}
        roots = {}
        for sibling in ordinary.values():
            if KtJvmInfo not in sibling:
                continue
            excluded.update(_files(sibling[JavaInfo].transitive_runtime_jars))
            runfiles = sibling[DefaultInfo].default_runfiles
            if runfiles:
                excluded.update(_files(runfiles.files))
                links.update({(s.path, s.target_file): True for s in runfiles.symlinks.to_list()})
                roots.update({(s.path, s.target_file): True for s in runfiles.root_symlinks.to_list()})
        sibling_index.append((excluded, links, roots))
        return sibling_index[0]

    # Java imports can install just the direct outputs of runtime_deps
    # into default runfiles. Kotlin also installs their transitive classpath.
    # Supply only the missing jars, whether the dependency is described or not.
    for dep in ordinary.values():
        if KtJvmInfo in dep or JavaInfo not in dep or not dep[JavaInfo].transitive_runtime_jars:
            continue
        extra = _missing_runtime_jars(dep)
        if extra:
            extra = _without(extra, kotlin_sibling_inputs()[0])
        if not extra:
            continue
        if dep[DefaultInfo].files_to_run.executable:
            entries.append(describe.entry(name = dep.label, content = extra))
        else:
            entries.extend(_jar_entries(dep.label, extra, supplemental = True))

    # The supplemental jars above also apply to opaque Java wrappers.
    def foreign(c, dep):
        excluded, links, roots = (stdlibs, {}, {}) if KtJvmInfo in dep else kotlin_sibling_inputs()
        parts = [_without(dep[JavaInfo].transitive_runtime_jars, excluded)] if KtJvmInfo in dep and JavaInfo in dep else []
        runfiles = dep[DefaultInfo].default_runfiles
        if runfiles != None:
            if excluded and not runfiles.empty_filenames:
                runfiles = c.runfiles(
                    transitive_files = _without(runfiles.files, excluded),
                    symlinks = depset([s for s in runfiles.symlinks.to_list() if (s.path, s.target_file) not in links]),
                    root_symlinks = depset([s for s in runfiles.root_symlinks.to_list() if (s.path, s.target_file) not in roots]),
                )
            parts.append(runfiles)
        return _entry(dep, describe.union(c, parts))

    def described_ordinary(_c, dep):
        # A neverlink Kotlin dependency can propagate data that a normal
        # sibling already owns, even though it contributes no classpath jars.
        if KtJvmInfo in dep and not dep[JavaInfo].transitive_runtime_jars:
            for sibling in ordinary.values():
                if KtJvmInfo in sibling and sibling[JavaInfo].transitive_runtime_jars and _runfiles_subset(dep[DefaultInfo].default_runfiles, sibling[DefaultInfo].default_runfiles):
                    return None
        return "forward"

    specs = []
    for name in attrs._runfiles_group_attrs:
        if forwarding and name == "associates":
            continue
        if name == "data":
            specs.append(describe.merge_from(name, fallback = data_edge, on_described = described_data))
        elif name == "associates" or (imported and name in ["exports", "runtime_deps"]):
            specs.append(describe.merge_from(name, fallback = classpath, on_described = described_classpath))
        else:
            specs.append(describe.merge_from(name, fallback = foreign, on_described = described_ordinary))
    return specs

def _shared_jar(jar):
    return describe.entry(
        name = jar.owner,
        content = depset([jar]),
        kind = "third_party",
        rank = describe.RANK_SHARED_DEPS,
        merge_affinity = "rules_java",
    )

def _needs_synthetic_runfiles_tree(target, attrs):
    # A legacy Python initializer supplier runs again on the merged tree.
    # It can add __init__.py beside JDK shared libraries, or suppress a
    # child's placeholder when another edge supplies the real file. Starlark
    # cannot construct or filter empty_filenames independently of runfiles.
    inherited = {}
    for name in attrs._runfiles_group_attrs:
        if name == "associates":
            continue
        for dep in getattr(attrs, name, []):
            runfiles = dep[DefaultInfo].default_runfiles
            empty = runfiles.empty_filenames if runfiles else None
            if empty:
                # A nested Kotlin executable may already have fallen back to
                # its complete tree, including the same JDK and standard library.
                if KtJvmInfo in dep:
                    return True
                inherited.update(_files(empty))
    return inherited != _files(target[DefaultInfo].default_runfiles.empty_filenames)

def _describe(target, ctx):
    attrs = ctx.rule.attr
    imported = ctx.rule.kind == "kt_jvm_import"
    executable = target[DefaultInfo].files_to_run.executable

    # Coverage adds launcher-specific inputs. Older Bazel versions cannot
    # propagate aspects to toolchains. Keep the complete executable tree
    # for these cases and for legacy synthetic entries we cannot partition.
    can_walk_toolchains = bazel_features.rules.supports_toolchains_aspects_star or bazel_features.rules.aspect_propagation_context
    if executable and (
        not can_walk_toolchains or
        (ctx.rule.kind == "kt_jvm_test" and ctx.configuration.coverage_enabled) or
        _needs_synthetic_runfiles_tree(target, attrs)
    ):
        return describe.node(
            add = [describe.entry(
                name = ctx.label,
                content = target[DefaultInfo].default_runfiles,
                kind = "third_party" if ctx.label.repo_name else "first_party",
                merge_affinity = "rules_java",
            )],
            merge_from = [],
            executable_group = ctx.label,
        )
    if not imported and not can_walk_toolchains:
        return None
    neverlink = getattr(attrs, "neverlink", False)
    if neverlink and not imported and not (attrs.deps or attrs.exports or attrs.runtime_deps):
        # Only data contributes here. Keep each child's groups and skip the
        # classpath, including associates and the Kotlin toolchain.
        entries = []
        edges = _edge_specs(target, ctx, entries, imported = False, forwarding = True)
        return describe.node(add = entries, merge_from = edges)
    if neverlink:
        # The JVM classpath excludes this subtree, but Kotlin's caller still
        # merges its default runfiles (data, or the import's source/class jar).
        runfiles = target[DefaultInfo].default_runfiles
        shared = []
        if imported and attrs.srcjar and attrs.srcjar.label == Label("//third_party:empty.jar"):
            stub = target[KtJvmInfo].outputs.jars[0].source_jar
            if stub and stub in runfiles.files.to_list() and not runfiles.empty_filenames:
                shared.append(_shared_jar(stub))
                runfiles = ctx.runfiles(
                    transitive_files = _without(runfiles.files, {stub: True}),
                    symlinks = runfiles.symlinks,
                    root_symlinks = runfiles.root_symlinks,
                )
        return describe.node(add = shared + [describe.entry(
            name = ctx.label,
            content = runfiles,
            merge_affinity = "rules_java",
        )], merge_from = [])
    jars = list(target[JavaInfo].runtime_output_jars)
    entries = []

    # Source-less forwarding libraries use the toolchain's shared empty jar.
    forwarding = not executable and not imported and jars and jars[0].owner != ctx.label
    if forwarding:
        entries.append(_shared_jar(jars[0]))
        jars = []
    if imported:
        # Kotlin also puts the selected source jar in its default runfiles.
        artifact = target[KtJvmInfo].outputs.jars[0]
        if artifact.source_jar:
            if attrs.srcjar and attrs.srcjar.label == Label("//third_party:empty.jar") and artifact.source_jar in attrs.srcjar.files.to_list():
                entries.append(_shared_jar(artifact.source_jar))
            else:
                jars.append(artifact.source_jar)
    edges = _edge_specs(target, ctx, entries, imported, forwarding)
    if not imported and not forwarding:
        edges.append(describe.merge_from(toolchain = Label("//kotlin:kt_toolchain_type")))
    if executable:
        jars.append(executable)
        if ctx.rule.kind == "kt_jvm_test":
            jars.extend(attrs._bazel_test_runner[DefaultInfo].files.to_list())
        edges.append(describe.merge_from(
            toolchain = Label("@bazel_tools//tools/jdk:runtime_toolchain_type"),
            fallback = describe.synthesize(
                name = "rules_java#java_runtime",
                kind = "foundation",
                rank = describe.RANK_FOUNDATION,
                do_not_merge = True,
                merge_affinity = "rules_java",
            ),
        ))
    return describe.node(
        add = entries + ([describe.entry(
            name = ctx.label,
            content = depset(jars),
            kind = "third_party" if imported or ctx.label.repo_name else "first_party",
            rank = describe.RANK_SHARED_DEPS if imported else describe.RANK_EXECUTABLE,
            merge_affinity = "rules_java",
        )] if jars else []),
        merge_from = edges,
        executable_group = ctx.label if executable else None,
    )

jvm_describer = describe.make_describer_rule(describe = _describe)
