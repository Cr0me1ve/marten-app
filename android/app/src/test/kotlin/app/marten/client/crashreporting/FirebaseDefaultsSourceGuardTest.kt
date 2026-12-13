package app.marten.client.crashreporting

import java.io.File
import java.util.regex.Pattern
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FirebaseDefaultsSourceGuardTest {
    @Test
    fun `Firebase collection defaults remain disabled until current consent`() {
        val manifest = sourceFromRoot("src/main/AndroidManifest.xml")
        val iosInfoPlist = sourceFromRoot("../ios/Runner/Info.plist")
        val macosInfoPlist = sourceFromRoot("../macos/Runner/Info.plist")

        assertTrue(
            "Android must keep crash reporting disabled until consent and VPN route admission",
            hasAndroidManifestMetadataValue(manifest, "firebase_crashlytics_collection_enabled", false),
        )
        assertTrue(
            "Android messaging auto-init must remain disabled before push consent",
            hasAndroidManifestMetadataValue(manifest, "firebase_messaging_auto_init_enabled", false),
        )
        assertTrue(
            "iOS Crashlytics collection must be disabled by default",
            hasPlistBooleanValue(iosInfoPlist, "FirebaseCrashlyticsCollectionEnabled", false),
        )
        assertTrue(
            "iOS messaging auto-init must be disabled by default",
            hasPlistBooleanValue(iosInfoPlist, "FirebaseMessagingAutoInitEnabled", false),
        )
        assertTrue(
            "macOS Crashlytics collection must be disabled by default",
            hasPlistBooleanValue(macosInfoPlist, "FirebaseCrashlyticsCollectionEnabled", false),
        )
        assertTrue(
            "macOS messaging auto-init must be disabled by default",
            hasPlistBooleanValue(macosInfoPlist, "FirebaseMessagingAutoInitEnabled", false),
        )
    }

    @Test
    fun `Apple Firebase resources are optional and configure only after consent`() {
        val iosProject = sourceFromCandidates(
            listOf(
                "ios/Runner.xcodeproj/project.pbxproj",
                "../ios/Runner.xcodeproj/project.pbxproj",
                "../../ios/Runner.xcodeproj/project.pbxproj",
            ),
        )
        val macosProject = sourceFromCandidates(
            listOf(
                "macos/Runner.xcodeproj/project.pbxproj",
                "../macos/Runner.xcodeproj/project.pbxproj",
                "../../macos/Runner.xcodeproj/project.pbxproj",
            ),
        )
        val iosAppDelegate = sourceFromRoot("../ios/Runner/AppDelegate.swift")
        val macosWindow = sourceFromRoot("../macos/Runner/MainFlutterWindow.swift")

        for (project in listOf(iosProject, macosProject)) {
            assertFalse(
                "the default Firebase plist must not be a project file reference",
                project.contains("/* GoogleService-Info.plist */ = {isa = PBXFileReference"),
            )
            assertFalse(
                "the default Firebase plist must not be copied into app resources",
                project.contains("GoogleService-Info.plist in Resources"),
            )
            val firebasePhase = project.substringAfter(
                "/* [firebase_crashlytics] Crashlytics Upload Symbols */ = {",
                "",
            ).substringBefore("\n\t\t};")
            assertTrue(
                "the build phase must use an optional source plist under Runner",
                project.contains("Runner/MartenFirebase-Info.plist"),
            )
            assertTrue(
                "the default plist must be cleared from the built app",
                firebasePhase.contains("rm -f \\\"\${resource_dir}/GoogleService-Info.plist\\\""),
            )
            assertTrue(
                "the custom plist must only be copied when an optional source plist exists",
                firebasePhase.contains("if [ ! -f \\\"\${source_plist}\\\" ]; then") &&
                    firebasePhase.contains("cp \\\"\${source_plist}\\\" \\\"\${firebase_plist}\\\""),
            )
            assertTrue(
                "a stale custom plist must be removed when the optional source is absent",
                firebasePhase.contains("rm -f \\\"\${firebase_plist}\\\""),
            )
            assertFalse(
                "the optional plist must not be copied unconditionally as a project resource",
                project.contains("MartenFirebase-Info.plist in Resources"),
            )
        }
        assertTrue("iOS must include optional Firebase setup on a consent-gated channel", iosAppDelegate.contains("MartenOptionalFirebase"))
        assertTrue("iOS Firebase options must be prepared only when Dart invokes the optional channel", iosAppDelegate.contains("prepareOptionalFirebase()"))
        assertTrue("macOS Firebase options must be prepared only when Dart invokes the optional channel", macosWindow.contains("app.marten.client/optional_firebase"))
        assertTrue("the native setup must verify disclosure and an enabled optional choice", iosAppDelegate.contains("guard accepted && (diagnostics || push)"))
        assertTrue("the native setup must verify disclosure and an enabled optional choice", macosWindow.contains("guard accepted && (diagnostics || push)"))
    }

    @Test
    fun `android settings debug mode fallback and method channel wiring remain user controllable`() {
        val settings = sourceFromRoot("src/main/kotlin/app/marten/client/Settings.kt")
        val handler = sourceFromRoot("src/main/kotlin/app/marten/client/MethodHandler.kt")
        val handlerFallbackAssignments = "Settings.debugMode = args[\"debug\"] as Boolean? ?: true"

        assertTrue(
            "Android debug-mode preference should default to enabled when unset",
            settings.contains("getBoolean(SettingsKey.DEBUG_MODE, true)"),
        )
        assertTrue(
            "setup and start should use caller-provided debug value with enabled-by-default fallback",
            handler.contains(handlerFallbackAssignments),
        )
        assertEquals(
            "setup and start should both assign fallback-enabled debug mode",
            2,
            handler.split(handlerFallbackAssignments).size - 1,
        )
        assertTrue(
            "user-provided debug mode must continue to control native core startup",
            handler.contains("Mobile.setDebug(Settings.debugMode)"),
        )
        assertFalse(
            "hardcoded disable path should remain explicit and reachable",
            handler.contains("as Boolean? ?: false"),
        )
    }

    @Test
    fun `hasProcessNetworkAdmission requires active VPN service ownership and network admission diagnostics`() {
        val boxService = sourceFromRoot("src/main/kotlin/app/marten/client/bg/BoxService.kt")
        val processAdmission = functionBody(boxService, "hasProcessNetworkAdmission")

        assertTrue(
            "process admission must remain tied to VPNService instance",
            processAdmission.contains("service is VPNService"),
        )
        assertTrue(
            "process admission must require descriptor retention before admitting traffic",
            processAdmission.contains("hasRetainedVpnDescriptor()"),
        )
        assertTrue(
            "process admission must require diagnostics approval",
            processAdmission.contains("NativeCrashDiagnostics.isNetworkAdmissionAllowed()"),
        )
    }

    private fun hasAndroidManifestMetadataValue(manifest: String, name: String, expectedEnabled: Boolean): Boolean {
        val pattern = Pattern.compile(
            """<meta-data[^>]*android:name=['\"]$name['\"][^>]*android:value=['\"]([^'\"]+)['\"][^>]*/>""",
        )
        val match = pattern.matcher(manifest).run {
            if (find()) group(1) else null
        } ?: return false
        return if (expectedEnabled) {
            match.equals("true", ignoreCase = true)
        } else {
            match.equals("false", ignoreCase = true)
        }
    }

    private fun hasPlistBooleanValue(plist: String, key: String, expected: Boolean): Boolean {
        val pattern = Pattern.compile(
            """<key>$key</key>\s*<(true|false)\/>""",
            Pattern.DOTALL,
        )
        val match = pattern.matcher(plist).takeIf { it.find() } ?: return false
        return match.group(1) == expected.toString()
    }

    private fun sourceFromRoot(relative: String): String = sourceFromCandidates(
        listOf(
            relative,
            "android/$relative",
            "../android/$relative",
            "../../android/$relative",
            "android/app/$relative",
            "../android/app/$relative",
        ),
    )

    private fun sourceFromCandidates(candidates: List<String>): String {
        val source = candidates
            .map { File(it) }
            .firstOrNull { it.isFile }
        require(source != null) { "missing source for candidates: ${candidates.joinToString()}" }
        return source.readText()
    }

    private fun functionBody(source: String, name: String): String {
        val declaration = source.indexOf("fun $name")
        check(declaration >= 0) { "function $name not found" }
        val nextFun = source.indexOf("\n\n    private fun ", declaration + "fun ".length)
        return if (nextFun < 0) {
            source.substring(declaration)
        } else {
            source.substring(declaration, nextFun)
        }
    }
}
