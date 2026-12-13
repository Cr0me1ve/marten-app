package app.marten.client.bg

import app.marten.client.constant.PerAppProxyMode
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class VpnAppRoutingPolicyTest {
    @Test
    fun `VPN establishment applies resolved split routing without bypass or package name logs`() {
        val vpnService = vpnServiceSource()
        val openTun = functionBody(vpnService, "openRemoteTun")
        val codeOnly = vpnService.lines()
            .filterNot { it.trimStart().startsWith("//") }
            .joinToString("\n")

        assertTrue("openTun must reduce user and subscription settings to one routing plan", openTun.contains("resolveVpnAppRoutingPlan("))
        assertTrue(openTun.contains("ownPackageName = packageName"))
        assertTrue(openTun.contains("val (perAppMode, perAppPackages) = Settings.perAppProxySelection()"))
        assertTrue(openTun.contains("perAppProxyMode = perAppMode"))
        assertTrue(openTun.contains("perAppProxyPackages = perAppPackages"))
        assertFalse("VPN routing must not read the mode and selected packages independently", openTun.contains("Settings.perAppProxyMode"))
        assertFalse(openTun.contains("Settings.perAppProxyList"))
        assertTrue(openTun.contains("optionIncludePackages = optionIncludePackages"))
        assertTrue(openTun.contains("optionExcludePackages = optionExcludePackages"))
        assertTrue(openTun.contains("val optionIncludePackages = options.includePackage"))
        assertTrue(openTun.contains("val optionExcludePackages = options.excludePackage"))

        val selection = functionBody(settingsSource(), "perAppProxySelection")
        assertTrue("mode and package list must come from one SharedPreferences map snapshot", selection.contains("val snapshot = preferences.all"))
        assertEquals("the selection helper must read preferences.all once", 1, Regex("preferences\\.all").findAll(selection).count())
        assertTrue(selection.contains("snapshot[SettingsKey.PER_APP_PROXY_MODE]"))
        assertTrue(selection.contains("snapshot[listKey]"))
        assertFalse("the snapshot helper must not re-read either setting", selection.contains("preferences.getString("))

        val includeHelper = blockBody(vpnService, vpnService.indexOf("private fun addIncludePackage"))
        val excludeHelper = blockBody(vpnService, vpnService.indexOf("private fun addExcludePackage"))
        val includePlan = blockBody(openTun, openTun.indexOf("is VpnAppRoutingPlan.IncludeOnly"))
        val excludePlan = blockBody(openTun, openTun.indexOf("is VpnAppRoutingPlan.Exclude"))
        assertTrue("IncludeOnly must install Android allowed-app rules", includeHelper.contains("builder.addAllowedApplication(packageName)"))
        assertTrue("IncludeOnly must invoke its allowed-app helper", includePlan.contains("addIncludePackage(builder, routedPackage)"))
        assertTrue("Exclude must install Android disallowed-app rules", excludeHelper.contains("builder.addDisallowedApplication(packageName)"))
        assertTrue("Exclude must invoke its disallowed-app helper", excludePlan.contains("addExcludePackage(builder, bypassedPackage)"))

        assertFalse("VPN routing must never enable physical-network bypass", codeOnly.contains("allowBypass("))
        assertFalse("split-routing logs must not reveal an allowed package", openTun.contains("\$routedPackage"))
        assertFalse("split-routing logs must not reveal an excluded package", openTun.contains("\$bypassedPackage"))

        assertTrue("IncludeOnly must count only successfully installed external apps", includePlan.contains("var installedExternalApplications = 0"))
        assertTrue(includePlan.contains("if (routedPackage != packageName)"))
        assertTrue(includePlan.contains("installedExternalApplications += 1"))
        assertTrue("an empty effective IncludeOnly route must fail closed", includePlan.contains("check(installedExternalApplications > 0)"))

        assertTrue("at least one real address family must be available", openTun.contains("check(hasInet4Address || hasInet6Address)"))
        assertTrue(openTun.contains("if (!hasInet4Address)"))
        assertTrue(openTun.contains("builder.addAddress(STRICT_UNSUPPORTED_IPV4_ADDRESS"))
        assertTrue(openTun.contains("if (!hasInet6Address)"))
        assertTrue(openTun.contains("builder.addAddress(STRICT_UNSUPPORTED_IPV6_ADDRESS"))
        assertTrue(openTun.contains("builder.addRoute(\"0.0.0.0\", 0)"))
        assertTrue(openTun.contains("builder.addRoute(\"::\", 0)"))
    }

    @Test
    fun `routing policy scenarios preserve package order and fail closed on empty effective routes`() {
        val cases = listOf(
            RoutingCase(
                name = "include mode retains the client when selection is empty",
                mode = PerAppProxyMode.INCLUDE,
                selected = emptyList(),
                optionInclude = emptyList(),
                optionExclude = emptyList(),
                expected = ExpectedPlan.Include(listOf("app.marten.client")),
            ),
            RoutingCase(
                name = "include mode trims and deduplicates selected packages while subscription excludes win",
                mode = PerAppProxyMode.INCLUDE,
                selected = listOf("com.pkg.one", " ", "com.pkg.two", "com.pkg.one", "com.pkg.three"),
                optionInclude = emptyList(),
                optionExclude = listOf("com.pkg.three", "  ", "com.marten", "com.pkg.two"),
                expected = ExpectedPlan.Include(listOf("com.pkg.one", "app.marten.client")),
            ),
            RoutingCase(
                name = "include mode reduces a fully bypassed selection to the client package alone",
                mode = PerAppProxyMode.INCLUDE,
                selected = listOf("com.direct"),
                optionInclude = emptyList(),
                optionExclude = listOf("com.direct"),
                expected = ExpectedPlan.Include(listOf("app.marten.client")),
            ),
            RoutingCase(
                name = "exclude mode merges user and subscription exclusions but never excludes the client",
                mode = PerAppProxyMode.EXCLUDE,
                selected = listOf("app.marten.client", "com.blocked.one", "com.blocked.one", "com.blocked.two"),
                optionInclude = listOf("ignored", "ignored"),
                optionExclude = listOf("com.marten.client", "com.blocked.two", "com.blocked.two"),
                expected = ExpectedPlan.Exclude(setOf("com.blocked.one", "com.blocked.two", "com.marten.client")),
            ),
            RoutingCase(
                name = "off mode uses subscription include semantics when that list is populated",
                mode = PerAppProxyMode.OFF,
                selected = listOf("ignored"),
                optionInclude = listOf("com.direct.one", "com.direct.one", "com.both", "com.both"),
                optionExclude = listOf("com.both", "com.blocked"),
                expected = ExpectedPlan.Include(listOf("com.direct.one", "app.marten.client")),
            ),
            RoutingCase(
                name = "off mode falls back to normalized exclusions without excluding the client",
                mode = PerAppProxyMode.OFF,
                selected = listOf("com.user", "com.user"),
                optionInclude = emptyList(),
                optionExclude = listOf(
                    " ",
                    "com.blocked.one",
                    "app.marten.client",
                    "com.marten",
                    "com.blocked.one",
                ),
                expected = ExpectedPlan.Exclude(setOf("com.blocked.one", "com.marten")),
            ),
        )

        cases.forEach { case ->
            assertPlan(case.name, case.expected, resolveVpnAppRoutingPlan(
                ownPackageName = "app.marten.client",
                perAppProxyMode = case.mode,
                perAppProxyPackages = case.selected,
                optionIncludePackages = case.optionInclude,
                optionExcludePackages = case.optionExclude,
            ))
        }
    }

    @Test
    fun `invalid mode fails closed`() {
        val invalidMode = runCatching {
            resolveVpnAppRoutingPlan(
                ownPackageName = "app.marten.client",
                perAppProxyMode = "invalid-mode",
                perAppProxyPackages = listOf("com.allowed"),
                optionIncludePackages = emptyList(),
                optionExcludePackages = emptyList(),
            )
        }.exceptionOrNull()
        assertTrue(invalidMode is IllegalStateException)
        assertEquals("android: invalid per-app VPN routing mode", invalidMode?.message)
    }

    private fun assertPlan(name: String, expected: ExpectedPlan, actual: VpnAppRoutingPlan) {
        when (expected) {
            is ExpectedPlan.Include -> {
                assertTrue("$name: expected IncludeOnly but got $actual", actual is VpnAppRoutingPlan.IncludeOnly)
                assertEquals(name, expected.packages, (actual as VpnAppRoutingPlan.IncludeOnly).packages)
            }
            is ExpectedPlan.Exclude -> {
                assertTrue("$name: expected Exclude but got $actual", actual is VpnAppRoutingPlan.Exclude)
                assertEquals(name, expected.packages, (actual as VpnAppRoutingPlan.Exclude).packages.toSet())
            }
        }
    }

    private sealed class ExpectedPlan {
        data class Include(val packages: List<String>) : ExpectedPlan()
        data class Exclude(val packages: Set<String>) : ExpectedPlan()
    }

    private data class RoutingCase(
        val name: String,
        val mode: String,
        val selected: List<String>,
        val optionInclude: List<String>,
        val optionExclude: List<String>,
        val expected: ExpectedPlan,
    )

    private fun vpnServiceSource(): String {
        val source = File("src/main/kotlin/app/marten/client/bg/VPNService.kt")
        check(source.isFile) { "missing production source ${source.path}" }
        return source.readText()
    }

    private fun settingsSource(): String {
        val source = File("src/main/kotlin/app/marten/client/Settings.kt")
        check(source.isFile) { "missing production source ${source.path}" }
        return source.readText()
    }

    private fun functionBody(source: String, name: String): String {
        val declaration = source.indexOf("fun $name")
        require(declaration >= 0) { "missing function $name" }
        val start = source.indexOf('{', declaration)
        require(start >= 0) { "function $name has no body" }
        var depth = 0
        for (index in start until source.length) {
            when (source[index]) {
                '{' -> depth++
                '}' -> if (--depth == 0) return source.substring(start + 1, index)
            }
        }
        error("function $name body does not close")
    }

    private fun blockBody(source: String, declaration: Int): String {
        require(declaration >= 0) { "missing block declaration" }
        val start = source.indexOf('{', declaration)
        var depth = 0
        for (index in start until source.length) {
            when (source[index]) {
                '{' -> depth++
                '}' -> if (--depth == 0) return source.substring(start + 1, index)
            }
        }
        error("block does not close")
    }
}
