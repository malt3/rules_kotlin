package sample

import com.google.devtools.build.runfiles.Runfiles
import java.io.File

fun main() {
    val runfiles = Runfiles.preload().unmapped()
    val path = runfiles.rlocation("_main/src/test/starlark/runfiles_groups/message.txt")
    check(File(path).readText().trim() == greeting())
    for (link in listOf("_main/links/message", "root-message")) {
        check(File(runfiles.rlocation(link)).readText().trim() == greeting())
    }
    check(Vendor.text() == greeting())
    check(runCatching { Class.forName("sample.CompileOnly") }.exceptionOrNull() is ClassNotFoundException)
    println(greeting())
}
