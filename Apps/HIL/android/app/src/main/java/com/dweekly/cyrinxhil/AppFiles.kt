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
}
