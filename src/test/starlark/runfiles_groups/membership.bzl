"""Assert artifact ownership through the identity packaging aspect."""

load("@rules_java//java:defs.bzl", "JavaInfo")
load("@rules_runfiles_group//runfiles_group:describe.bzl", "describe")
load("@rules_runfiles_group//runfiles_group:identity_packager.bzl", "RunfilesGroupIdentityInfo", "runfiles_groups_identity_aspect")
load("@rules_runfiles_group//runfiles_group:packager.bzl", "packager")

def _whole_tree(ctx, groups):
    # Without toolchain aspects the launcher describes the complete tree
    # as one JVM group. The parity tests also check links and empty files.
    app = ctx.attr.binary
    group = groups.by_name.get(app.label)
    expected = {f: True for f in app[DefaultInfo].default_runfiles.files.to_list()}
    actual = {f: True for f in packager.files(group.handle).to_list()} if group else {}
    return [AnalysisTestResultInfo(
        success = len(groups.groups) == 1 and group != None and group.merge_affinity == "rules_java" and actual == expected,
        message = "Expected a single complete JVM group for %s without toolchain aspects" % app.label,
    )]

def _impl(ctx):
    app = ctx.attr.binary
    groups = packager.finalize(ctx, app[RunfilesGroupIdentityInfo], packager.IDENTITY_OPS, aspect_hints = [])
    if not packager.TOOLCHAINS_ASPECTS:
        return _whole_tree(ctx, groups)
    owners = {}
    for group in groups.groups:
        for f in packager.files(group.handle).to_list():
            owners.setdefault(f, []).append(group.name)
    expected = {
        ctx.file.data_file: [ctx.attr.data_file.label],
        app[DefaultInfo].files_to_run.executable: [app.label],
    }
    for t in [app, ctx.attr.library, ctx.attr.imported]:
        for jar in t[JavaInfo].runtime_output_jars:
            expected[jar] = [t.label]
    for jar in ctx.attr.imported[JavaInfo].source_jars:
        expected[jar] = [ctx.attr.imported.label]
    for jar in ctx.attr.compile_only[JavaInfo].runtime_output_jars:
        expected[jar] = []
    errors = ["%s expected %s, got %s" % (f, names, owners.get(f, [])) for f, names in expected.items() if owners.get(f, []) != names]
    jdk = groups.by_name.get("rules_java#java_runtime")
    for java_file in ctx.toolchains["@bazel_tools//tools/jdk:runtime_toolchain_type"].java_runtime.files.to_list():
        if owners.get(java_file) != ["rules_java#java_runtime"]:
            errors.append("wrong JDK owner for %s" % java_file)
            break
    if not jdk or not jdk.do_not_merge or jdk.kind != "foundation" or jdk.rank != describe.RANK_FOUNDATION:
        errors.append("missing protected foundation group for the JDK")
    for name in [app.label, ctx.attr.imported.label, ctx.attr.library.label, "rules_java#java_runtime"]:
        if name not in groups.by_name or groups.by_name[name].merge_affinity != "rules_java":
            errors.append("expected JVM merge affinity for %s" % name)
    return [AnalysisTestResultInfo(success = not errors, message = "\n".join(errors))]

membership_test = rule(
    implementation = _impl,
    analysis_test = True,
    toolchains = ["@bazel_tools//tools/jdk:runtime_toolchain_type"],
    attrs = {
        "binary": attr.label(aspects = [runfiles_groups_identity_aspect]),
        "imported": attr.label(),
        "library": attr.label(),
        "data_file": attr.label(allow_single_file = True),
        "compile_only": attr.label(),
    },
)

def _edge_membership(ctx):
    dep = ctx.attr.dependency
    groups = packager.finalize(ctx, ctx.attr.binary[RunfilesGroupIdentityInfo], packager.IDENTITY_OPS, aspect_hints = [])
    if not packager.TOOLCHAINS_ASPECTS:
        return _whole_tree(ctx, groups)

    # A classpath-only edge installs generated jars under their producers.
    # When also installed as data, the import owns its own jar and sources,
    # the library owns its outputs (including jdeps), and data stays separate.
    by_file = {}
    for group in groups.groups:
        for f in packager.files(group.handle).to_list():
            by_file.setdefault(f, []).append(group.name)
    expected = {}
    for f in dep[JavaInfo].transitive_runtime_jars.to_list():
        expected[f] = [f.owner] if ctx.attr.classpath else []
    for f in dep[DefaultInfo].files.to_list():
        expected[f] = [dep.label] if ctx.attr.data_edge else []
    for f in dep[DefaultInfo].default_runfiles.files.to_list():
        if ctx.attr.data_edge:
            expected[f] = [ctx.attr.imported.label if f in ctx.attr.imported[DefaultInfo].default_runfiles.files.to_list() else f.owner]
        elif f not in expected:
            expected[f] = []
    errors = ["%s expected %s, got %s" % (f, names, by_file.get(f, [])) for f, names in expected.items() if by_file.get(f, []) != names]
    return [AnalysisTestResultInfo(success = not errors, message = "\n".join(errors))]

edge_membership_test = rule(
    implementation = _edge_membership,
    analysis_test = True,
    attrs = {
        "binary": attr.label(aspects = [runfiles_groups_identity_aspect]),
        "dependency": attr.label(),
        "imported": attr.label(),
        "classpath": attr.bool(),
        "data_edge": attr.bool(),
    },
)

def _linked_data(ctx):
    f = ctx.file.src
    return [DefaultInfo(files = depset([f]), runfiles = ctx.runfiles(
        symlinks = {"links/message": f},
        root_symlinks = {"root-message": f},
    ))]

linked_data = rule(implementation = _linked_data, attrs = {"src": attr.label(allow_single_file = True)})

def _opaque_java_data_impl(ctx):
    return [
        JavaInfo(output_jar = ctx.file.jar, compile_jar = ctx.file.jar),
        DefaultInfo(files = depset([ctx.file.jar, ctx.file.extra]), runfiles = ctx.runfiles()),
    ]

opaque_java_data = rule(implementation = _opaque_java_data_impl, attrs = {"jar": attr.label(allow_single_file = True), "extra": attr.label(allow_single_file = True)})

def _child_ownership(ctx):
    groups = packager.finalize(ctx, ctx.attr.binary[RunfilesGroupIdentityInfo], packager.IDENTITY_OPS, aspect_hints = [])
    if not packager.TOOLCHAINS_ASPECTS:
        return _whole_tree(ctx, groups)
    errors = []
    if ctx.attr.guest and groups.by_name[ctx.attr.guest.label].merge_affinity != "rules_other":
        errors.append("lost foreign merge affinity for %s" % ctx.attr.guest.label)
    for child in ctx.attr.children:
        files = child[JavaInfo].runtime_output_jars if JavaInfo in child else child[DefaultInfo].files.to_list()
        for f in files:
            owners = [g.name for g in groups.groups if f in packager.files(g.handle).to_list()]
            if owners != [child.label]:
                errors.append("%s expected %s, got %s" % (f, child.label, owners))
    return [AnalysisTestResultInfo(success = not errors, message = "\n".join(errors))]

child_ownership_test = rule(
    implementation = _child_ownership,
    analysis_test = True,
    attrs = {
        "binary": attr.label(aspects = [runfiles_groups_identity_aspect]),
        "children": attr.label_list(allow_files = True),
        "guest": attr.label(),
    },
)

def _describe_guest(target, ctx):
    return describe.node(
        add = [describe.entry(name = ctx.label, content = depset([target[DefaultInfo].files_to_run.executable]), merge_affinity = "rules_other")],
        merge_from = [describe.merge_from("data", fallback = "synthesize")],
        executable_group = ctx.label,
    )

guest_describer = describe.make_describer_rule(describe = _describe_guest)

def _guest(ctx):
    executable = ctx.actions.declare_file(ctx.label.name)
    metadata = ctx.actions.declare_file(ctx.label.name + ".metadata")
    ctx.actions.write(executable, "#!/bin/sh\nexit 0\n", is_executable = True)
    ctx.actions.write(metadata, "installed by the parent data edge")
    providers = [DefaultInfo(
        executable = executable,
        files = depset([executable, metadata]),
        runfiles = ctx.runfiles(files = ctx.files.data).merge_all([dep[DefaultInfo].default_runfiles for dep in ctx.attr.data]),
    )]
    if ctx.file.jar:
        providers.append(JavaInfo(output_jar = ctx.file.jar, compile_jar = ctx.file.jar))
    return providers

guest = rule(
    implementation = _guest,
    executable = True,
    attrs = {
        "data": attr.label_list(allow_files = True),
        "jar": attr.label(allow_single_file = True),
        "_runfiles_group_attrs": attr.string_list(default = ["data"]),
        "_aspect_rule_hints": attr.label_list(default = [Label(":guest_describer")]),
    },
)

# A foreign JVM rule describes its default runfiles. Kotlin data also
# installs its files-to-build, including a jar absent from that description.
def _describe_java_data(target, ctx):
    return describe.node(add = [describe.entry(
        name = ctx.label,
        content = target[DefaultInfo].default_runfiles,
        merge_affinity = "rules_other",
    )])

java_data_describer = describe.make_describer_rule(describe = _describe_java_data)

def _described_java_data_impl(ctx):
    jar = ctx.file.jar
    if ctx.attr.own_jar:
        jar = ctx.actions.declare_file(ctx.label.name + ".jar")
        ctx.actions.symlink(output = jar, target_file = ctx.file.jar)
    return [
        JavaInfo(output_jar = jar, compile_jar = jar),
        DefaultInfo(files = depset([jar, ctx.file.extra]), runfiles = ctx.runfiles(files = [ctx.file.data])),
    ]

described_java_data = rule(
    implementation = _described_java_data_impl,
    attrs = {
        "jar": attr.label(allow_single_file = True),
        "extra": attr.label(allow_single_file = True),
        "data": attr.label(allow_single_file = True),
        "own_jar": attr.bool(default = True),
        "_runfiles_group_attrs": attr.string_list(default = []),
        "_aspect_rule_hints": attr.label_list(default = [Label(":java_data_describer")]),
    },
)

def _opaque_wrapper(ctx):
    dep = ctx.attr.dep
    return [
        dep[JavaInfo],
        DefaultInfo(runfiles = dep[DefaultInfo].default_runfiles.merge(ctx.runfiles(files = ctx.files.extra))),
    ]

opaque_wrapper = rule(
    implementation = _opaque_wrapper,
    attrs = {
        "dep": attr.label(providers = [JavaInfo]),
        "extra": attr.label(allow_single_file = True),
    },
)

def _directory_projection(ctx):
    if not ctx.file.leaf:
        return [DefaultInfo(runfiles = ctx.runfiles(symlinks = {ctx.file.directory.short_path: ctx.file.directory}))]
    return [DefaultInfo(runfiles = ctx.runfiles(symlinks = {
        "outer/package": ctx.file.directory,
        "outer/package/leaf.py": ctx.file.leaf,
    }))]

directory_projection = rule(
    implementation = _directory_projection,
    attrs = {
        "directory": attr.label(allow_single_file = True),
        "leaf": attr.label(allow_single_file = True),
    },
)

def _dormant(ctx):
    # Supply real files for every current package initializer. The supplier
    # survives, but there are no synthetic entries until a sibling is added.
    child = ctx.attr.guest[DefaultInfo].default_runfiles
    rf = child.merge(ctx.runfiles(symlinks = {
        name: ctx.file.src
        for name in child.empty_filenames.to_list()
    }))
    if rf.empty_filenames:
        fail("Expected a dormant initializer supplier")
    return [DefaultInfo(runfiles = rf)]

dormant = rule(
    implementation = _dormant,
    attrs = {"guest": attr.label(), "src": attr.label(allow_single_file = True)},
)

def _initializer_supplier(ctx):
    # The packager must be able to ask Bazel for the initializers again
    # after dropping the nested path hidden by the directory mapping.
    info = ctx.attr.binary[RunfilesGroupIdentityInfo]
    probe = ctx.runfiles(symlinks = {
        "probe/module.py": ctx.attr.binary[DefaultInfo].files_to_run.executable,
    })
    for part in depset(transitive = [info.owned, info.shared]).to_list():
        for _, handle in part.pieces.to_list() or [(None, part.handle)]:
            rf = packager.runfiles(ctx, handle)
            if any([s.path == "outer/package/leaf.py" for s in rf.symlinks.to_list()]):
                continue
            if ctx.file.masked and ctx.file.masked in rf.files.to_list():
                continue
            if "probe/__init__.py" in rf.merge(probe).empty_filenames.to_list():
                return [AnalysisTestResultInfo(success = True, message = "")]
    return [AnalysisTestResultInfo(success = False, message = "Initializer supplier is inseparable from the masked path")]

initializer_supplier_test = rule(
    implementation = _initializer_supplier,
    analysis_test = True,
    attrs = {
        "binary": attr.label(aspects = [runfiles_groups_identity_aspect]),
        "masked": attr.label(allow_single_file = True),
    },
)
