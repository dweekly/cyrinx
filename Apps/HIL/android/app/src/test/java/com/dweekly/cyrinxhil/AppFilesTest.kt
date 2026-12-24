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

    private fun inputRefused(base: File, path: String, staging: File) {
        try {
            AppFiles.input(base, path, staging)
            fail("accepted $path")
        } catch (_: IllegalArgumentException) {
        }
    }

    @Test
    fun inputsComeFromTheAppOrTheStagingDirectory() {
        val base = temp.newFolder("files")
        val staging = temp.newFolder("staging")
        assertEquals(File(base.canonicalFile, "x.pcm"), AppFiles.input(base, "x.pcm", staging))
        assertEquals(File(base.canonicalFile, "x.pcm"), AppFiles.input(base, "$base/x.pcm", staging))
        assertEquals(File(staging.canonicalFile, "tx.pcm"), AppFiles.input(base, "$staging/tx.pcm", staging))
    }

    @Test
    fun inputsFromAnywhereElseAreRefused() {
        val base = temp.newFolder("files")
        val staging = temp.newFolder("staging")
        val secret = temp.newFile("secret")
        temp.newFolder("staging-other")
        inputRefused(base, secret.path, staging)
        inputRefused(base, "../secret", staging)
        inputRefused(base, "$staging/../secret", staging)
        inputRefused(base, "$staging-other/x", staging)
        inputRefused(base, staging.path, staging)
        Files.createSymbolicLink(File(staging, "link").toPath(), secret.toPath())
        inputRefused(base, "$staging/link", staging)
    }

    @Test
    fun aRunNameWithFilesLeftFromAnEarlierRunIsRefused() {
        for (left in listOf("a.events.jsonl", "a.summary.json", "a.received-3.bin")) {
            val base = temp.newFolder()
            File(base, left).writeText("x")
            try {
                AppFiles.unusedRun(base, "a")
                fail("accepted a name with $left present")
            } catch (_: IllegalArgumentException) {
            }
            assertEquals("a.b", AppFiles.unusedRun(base, "a.b"))
            // Files of runs whose names begin with "b" are not those of a run named "b".
            File(base, "b.events.jsonl.old.events.jsonl").writeText("x")
            File(base, "b.received-old.summary.json").writeText("x")
            assertEquals("b", AppFiles.unusedRun(base, "b"))
        }
    }
}
