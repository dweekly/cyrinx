package com.dweekly.cyrinxhil

import java.io.File

/**
 * Confines a file name from an automation intent to the app's own files directory. The
 * activity is exported, so any app on the phone can send it an intent; a path that named an
 * arbitrary file would let that app have this one read the file and play it as sound. Absolute
 * paths and any name whose canonical path (symbolic links resolved) leaves [base] are refused.
 */
object AppFiles {
    fun resolve(base: File, name: String): File {
        require(name.isNotEmpty()) { "empty file name" }
        require(!name.startsWith("/") && !File(name).isAbsolute) { "absolute paths are refused: $name" }
        val root = base.canonicalFile
        val file = File(root, name).canonicalFile
        require(file.path.startsWith(root.path + File.separator)) { "path leaves the app files directory: $name" }
        return file
    }

    /**
     * The name of a link run whose files (`<name>.events.jsonl`, `<name>.summary.json`,
     * `<name>.received-<n>.bin`) do not exist yet. A name used before is refused: a message or summary
     * the earlier run left would read as this one's.
     */
    fun unusedRun(base: File, name: String): String {
        val run = resolve(base, name)
        val used = Regex(Regex.escape(run.name) + """\.(events\.jsonl|summary\.json|received-\d+\.bin)""")
        val files = requireNotNull(run.parentFile?.list()) { "cannot list the directory of $name" }
        val left = files.firstOrNull { used.matches(it) }
        require(left == null) { "out_name $name was used by an earlier run ($left exists); give each run a new one" }
        return name
    }

    /**
     * An input file for an automation command: a name inside [base], an absolute path inside
     * [base], or a file under [staging], where `adb push` leaves files. Ordinary apps cannot
     * write to `/data/local/tmp`, so a file there came from the bench computer. Links are
     * resolved before the check.
     */
    fun input(base: File, path: String, staging: File = File("/data/local/tmp")): File {
        if (!path.startsWith("/")) return resolve(base, path)
        val file = File(path).canonicalFile
        val allowed = listOf(base, staging).any { file.path.startsWith(it.canonicalPath + File.separator) }
        require(allowed) { "path is outside the app files directory and $staging: $path" }
        return file
    }
}
