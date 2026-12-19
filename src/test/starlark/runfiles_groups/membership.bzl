"""Assert artifact ownership through the identity packaging aspect."""

load("@rules_java//java:defs.bzl", "JavaInfo")
load("@rules_runfiles_group//runfiles_group:describe.bzl", "describe")
load("@rules_runfiles_group//runfiles_group:identity_packager.bzl", "RunfilesGroupIdentityInfo", "runfiles_groups_identity_aspect")
load("@rules_runfiles_group//runfiles_group:packager.bzl", "packager")

def _impl(ctx):
    app = ctx.attr.binary
    groups = packager.finalize(ctx, app[RunfilesGroupIdentityInfo], packager.IDENTITY_OPS, aspect_hints = [])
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
    group = groups.by_name.get(dep.label)
    contents = []
    if ctx.attr.classpath:
        contents.append(dep[JavaInfo].transitive_runtime_jars)
    if ctx.attr.data_edge:
        contents.extend([dep[DefaultInfo].files, dep[DefaultInfo].default_runfiles.files])
    expected = {f: True for f in depset(transitive = contents).to_list()}
    actual = {f: True for f in packager.files(group.handle).to_list()} if group else {}
    return [AnalysisTestResultInfo(
        success = actual == expected,
        message = "For %s expected %s, got %s" % (dep.label, expected.keys(), actual.keys()),
    )]

edge_membership_test = rule(
    implementation = _edge_membership,
    analysis_test = True,
    attrs = {
        "binary": attr.label(aspects = [runfiles_groups_identity_aspect]),
        "dependency": attr.label(),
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
    errors = []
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
    },
)
