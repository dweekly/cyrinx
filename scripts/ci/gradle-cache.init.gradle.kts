// CI-only Gradle init script (the android job in .github/workflows/linux-gates.yml installs it into
// ~/.gradle/init.d/ and passes --build-cache). With the build cache on, Gradle would also skip a
// test task whose declared inputs match an earlier run. Some tests read files they do not declare
// (LinkCodesTest reads the C core's cyrinx_link.h), and a check should run its tests anyway, so
// test results are never taken from the cache.
allprojects {
    tasks.withType<Test>().configureEach {
        outputs.cacheIf("tests always run") { false }
        outputs.upToDateWhen { false }
    }
}
