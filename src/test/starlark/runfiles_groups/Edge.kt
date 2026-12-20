package sample

fun main(args: Array<String>) {
    val classpath = runCatching { Class.forName("sample.EdgeRuntime") }.isSuccess
    val data = java.io.File(System.getenv("JAVA_RUNFILES"), "_main/src/test/starlark/runfiles_groups/message.txt").isFile
    check(classpath == args.contains("classpath"))
    check(data == args.contains("data"))
    println("classpath=$classpath data=$data")
}
