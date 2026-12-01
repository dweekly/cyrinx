package com.dweekly.cyrinxhil

import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files

class AppFilesTest {
    @get:Rule
    val temp = TemporaryFolder()

    private fun refused(base: File, name: String) {
        try {
            AppFiles.resolve(base, name)
            fail("accepted $name")
        } catch (_: IllegalArgumentException) {
        }
    }

    @Test
    fun namesInsideTheDirectoryResolve() {
        val base = temp.newFolder("files")
        assertEquals(File(base.canonicalFile, "capture.f32"), AppFiles.resolve(base, "capture.f32"))
        assertEquals(File(base.canonicalFile, "sub/x.bin"), AppFiles.resolve(base, "sub/x.bin"))
        assertEquals(File(base.canonicalFile, "x.bin"), AppFiles.resolve(base, "sub/../x.bin"))
    }

    @Test
    fun escapesAreRefused() {
        val base = temp.newFolder("files")
        temp.newFile("secret")
        refused(base, "/etc/hosts")
        refused(base, "/data/local/tmp/input.f32")
        refused(base, "../secret")
        refused(base, "sub/../../secret")
        refused(base, "..")
        refused(base, ".")
        refused(base, "")
    }

    @Test
    fun aSiblingWithTheSamePrefixIsRefused() {
        val base = temp.newFolder("files")
        temp.newFolder("files-other")
        refused(base, "../files-other/x")
    }

    @Test
    fun symbolicLinksOutOfTheDirectoryAreRefused() {
        val base = temp.newFolder("files")
        val outside = temp.newFolder("outside")
        File(outside, "secret").writeText("x")
        Files.createSymbolicLink(File(base, "link").toPath(), outside.toPath())
        Files.createSymbolicLink(File(base, "file-link").toPath(), File(outside, "secret").toPath())
        refused(base, "link/secret")
        refused(base, "file-link")
    }
}
