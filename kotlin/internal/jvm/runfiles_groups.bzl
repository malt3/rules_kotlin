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

def _files(ds):
    return {f: True for f in ds.to_list()}

def _data_outputs(data, inherited, entries):
    # make_providers installs ctx.files.data in addition to the dependencies'
    # default runfiles. A jar, jdeps or launcher already in the latter keeps
    # its original owner, even when it arrived through another edge.
    outputs = {}
    for dep in data:
        for f in dep[DefaultInfo].files.to_list():
            if f not in inherited:
                outputs.setdefault(f, []).append(dep.label)

    by_label = {}
    for f, labels in outputs.items():
        owner = f.owner if f.owner in labels else min(labels)
        by_label.setdefault(owner, []).append(f)
    for label, files in by_label.items():
        # A described dependency can have its own affinity.
        entries.append(describe.entry(name = label, content = depset(files)))
    return outputs

def _classpath(target, attrs, deps, inherited, outputs, entries):
    # Only launchers install the runtime classpath. Libraries can also be
    # consumed as data (including by java_binary), so must never describe
    # these extra jars. Resolve the full classpath once at this boundary.
    claimed = _files(attrs._kt_toolchain[platform_common.ToolchainInfo].jvm_stdlibs.transitive_runtime_jars)
    claimed.update({f: True for f in target[JavaInfo].runtime_output_jars})
    by_owner = {}
    for jar in target[JavaInfo].transitive_runtime_jars.to_list():
        if jar not in inherited and jar not in outputs and jar not in claimed:
            by_owner.setdefault(jar.owner or target.label, []).append(jar)
    for owner, jars in by_owner.items():
        # A transitive or foreign producer can already have a named group.
        # A neutral supplement preserves its affinity.
        entries.append(describe.entry(
            name = owner,
            content = depset(jars),
            kind = "third_party" if owner.repo_name else "first_party",
            rank = describe.RANK_SHARED_DEPS if owner.repo_name else describe.RANK_EXECUTABLE,
            merge_affinity = "rules_java" if owner in deps and KtJvmInfo in deps[owner] else "",
        ))

def _record(index, rf):
    files, links, roots = index
    files.update(_files(rf.files))
    links.update({(l.path, l.target_file): True for l in rf.symlinks.to_list()})
    roots.update({(l.path, l.target_file): True for l in rf.root_symlinks.to_list()})

def _edge_specs(target, ctx, entries, executable):
    attrs = ctx.rule.attr
    names = attrs._runfiles_group_attrs
    deps = {d.label: d for name in names for d in getattr(attrs, name)}
    data = getattr(attrs, "data", [])
    if data or executable:
        inherited = _files(depset(transitive = [
            dep[DefaultInfo].default_runfiles.files
            for dep in deps.values()
            if dep[DefaultInfo].default_runfiles
        ]))
        outputs = _data_outputs(data, inherited, entries)
        if executable:
            _classpath(target, attrs, deps, inherited, outputs, entries)

    # A foreign wrapper may carry the same runfiles as a Kotlin sibling.
    # Prefer the Kotlin groups, then the first opaque edge for each input.
    # Preserve distinct links with the same destination for diagnostics.
    index = []

    def opaque(c, dep):
        rf = dep[DefaultInfo].default_runfiles
        if not rf:
            return None
        if len(deps) > 1 and KtJvmInfo not in dep and not rf.empty_filenames:
            if not index:
                index.extend([{}, {}, {}])
                for sibling in deps.values():
                    other = sibling[DefaultInfo].default_runfiles
                    if KtJvmInfo in sibling and other:
                        _record(index, other)
            files, links, roots = index
            if files or links or roots:
                unique = [f for f in rf.files.to_list() if f not in files]
                symlinks = [l for l in rf.symlinks.to_list() if (l.path, l.target_file) not in links]
                root_symlinks = [l for l in rf.root_symlinks.to_list() if (l.path, l.target_file) not in roots]
                if not (unique or symlinks or root_symlinks):
                    return None
                rf = c.runfiles(files = unique, symlinks = depset(symlinks), root_symlinks = depset(root_symlinks))
            _record(index, rf)
        return describe.entry(name = dep.label, content = rf)

    def described_data(c, dep):
        # Non-JVM libraries can describe a language-specific dependency view.
        # Kotlin data uses only default runfiles and the outputs above.
        if JavaInfo not in dep and not dep[DefaultInfo].files_to_run.executable:
            return opaque(c, dep)
        return "forward"

    return [
        describe.merge_from(name, fallback = opaque, on_described = described_data) if name == "data" else describe.merge_from(name, fallback = opaque)
        for name in names
    ]

def _shared_jar(jar):
    return describe.entry(
        name = jar.owner,
        content = depset([jar]),
        kind = "third_party",
        rank = describe.RANK_SHARED_DEPS,
        merge_affinity = "rules_java",
    )

def _needs_synthetic_runfiles_tree(target, ctx):
    attrs = ctx.rule.attr

    # A legacy Python initializer supplier runs again on the merged tree.
    # It can add __init__.py beside JDK shared libraries, or suppress a
    # child's placeholder when another edge supplies the real file. Starlark
    # cannot construct or filter empty_filenames independently of runfiles.
    inherited = {}
    for name in attrs._runfiles_group_attrs:
        for dep in getattr(attrs, name, []):
            runfiles = dep[DefaultInfo].default_runfiles
            empty = runfiles.empty_filenames if runfiles else None
            if empty:
                # A nested Kotlin executable may already have fallen back to
                # its complete tree, including the same JDK and standard library.
                if KtJvmInfo in dep:
                    return True
                inherited.update(_files(empty))
    rf = target[DefaultInfo].default_runfiles
    if inherited or rf.empty_filenames:
        return inherited != _files(rf.empty_filenames)
    if not (rf.files or rf.symlinks or rf.root_symlinks):
        return False

    # No public API exposes a dormant Python supplier. Ask Bazel with a
    # temporary module before deduplication can discard the supplier. The
    # probe is only used here and never enters the packaged runfiles.
    output = target[DefaultInfo].files.to_list()[0]
    probe = ctx.runfiles(symlinks = {"_rules_kotlin_probe/" + output.basename + "/module.py": output})
    return bool(rf.merge(probe).empty_filenames)

def _supplier_piece(ctx, dep):
    # A Python supplier can be dormant until a sibling contributes a
    # module. Its own empty_filenames need not contain any names yet.
    rf = dep[DefaultInfo].default_runfiles
    return describe.entry(name = ctx.label, content = rf) if rf else None

def _described_supplier(ctx, dep):
    info = dep[DefaultInfo]
    rf = info.default_runfiles
    if KtJvmInfo in dep or (rf and (JavaInfo in dep or info.files_to_run.executable) and rf.empty_filenames):
        # A nested JVM dependency or executable may itself combine the
        # supplier with a masked link. Preserve the original contributions.
        return "forward"

    # Retain the original tree if a dormant supplier could have been lost
    # when the child removed duplicate files from its own groups.
    return _supplier_piece(ctx, dep)

def _describe(target, ctx):
    attrs = ctx.rule.attr
    imported = ctx.rule.kind == "kt_jvm_import"
    executable = target[DefaultInfo].files_to_run.executable

    # Coverage adds launcher-specific inputs. Older Bazel versions cannot
    # propagate aspects to toolchains. Keep the complete tree for these
    # cases and for legacy synthetic entries we cannot partition.
    can_walk_toolchains = bazel_features.rules.supports_toolchains_aspects_star or bazel_features.rules.aspect_propagation_context
    synthetic = _needs_synthetic_runfiles_tree(target, ctx)
    if synthetic or (executable and (
        not can_walk_toolchains or
        (ctx.rule.kind == "kt_jvm_test" and ctx.configuration.coverage_enabled)
    )):
        rf = target[DefaultInfo].default_runfiles

        # A directory symlink here or in a parent may hide a module. After
        # dropping it a packager must ask Bazel which initializers remain. Keep
        # the supplier as a separate contribution to the same group, so the
        # packager can merge it with just the surviving inputs.
        kind = "third_party" if ctx.label.repo_name else "first_party"
        suppliers = []
        if synthetic:
            suppliers = [
                describe.merge_from(
                    name,
                    fallback = _supplier_piece,
                    on_described = _described_supplier,
                    into = ctx.label,
                    kind = kind,
                    rank = describe.RANK_EXECUTABLE,
                    do_not_merge = False,
                    merge_affinity = "rules_java",
                )
                for name in attrs._runfiles_group_attrs
            ]
        return describe.node(
            add = [describe.entry(
                name = ctx.label,
                content = rf,
                kind = kind,
                merge_affinity = "rules_java",
            )],
            merge_from = suppliers,
            executable_group = ctx.label if executable else None,
        )
    entries = []
    jars = list(target[JavaInfo].runtime_output_jars) if executable else []
    if imported:
        artifact = target[KtJvmInfo].outputs.jars[0]

        # Match kt_jvm_import_impl: the legacy jars form with no sources
        # installs neither jar in default runfiles.
        if artifact.source_jar:
            jars.append(artifact.class_jar)
            if attrs.srcjar and attrs.srcjar.label == Label("//third_party:empty.jar") and artifact.source_jar in attrs.srcjar.files.to_list():
                entries.append(_shared_jar(artifact.source_jar))
            else:
                jars.append(artifact.source_jar)
    edges = _edge_specs(target, ctx, entries, executable)
    if executable:
        edges.append(describe.merge_from(toolchain = Label("//kotlin:kt_toolchain_type")))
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
