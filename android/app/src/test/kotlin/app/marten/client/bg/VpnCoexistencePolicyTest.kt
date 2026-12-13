package app.marten.client.bg

import org.junit.Assert.assertEquals
import org.junit.Test

class VpnCoexistencePolicyTest {
    @Test
    fun `new generation admission preserves explicit transfer and blocks unsafe automatic takeover`() {
        val cases = listOf(
            AdmissionCase("proxy mode is not constrained by VPN slot", false, false, false, false, false, false, false),
            AdmissionCase("owned VPN generation continues while visibility is unknown", true, false, true, false, true, false, false),
            AdmissionCase("foreign active VPN wins over unknown owner", true, false, false, true, false, true, true),
            AdmissionCase("automatic startup fails closed when ownership is unknown", true, false, false, false, false, false, true),
            AdmissionCase("any known VPN blocks an unowned generation", true, false, false, true, true, false, true),
            AdmissionCase("current owned descriptor survives its own VPN snapshot", true, false, true, true, true, false, false),
            AdmissionCase("foreign VPN still wins while Marten ownership is visible", true, false, true, true, false, true, true),
            AdmissionCase("explicit user transfer can replace an active foreign VPN", true, true, false, true, true, true, false),
            AdmissionCase("explicit user transfer can resolve an unknown slot", true, true, false, false, false, false, false),
        )

        cases.forEach { case ->
            assertEquals(
                case.name,
                case.expectedReject,
                shouldRejectNewVpnGeneration(
                    vpnMode = case.vpnMode,
                    explicitUserStart = case.explicitStart,
                    currentGenerationOwnsVpn = case.ownsVpn,
                    vpnNetworkVisibilityKnown = case.visibilityKnown,
                    anyVpnNetworkActive = case.anyVpnActive,
                    externalVpnNetworkActive = case.externalVpnActive,
                ),
            )
        }
    }

    @Test
    fun `framework VPN retires only after exact core stop without revoked or foreign ownership`() {
        val cases = (0 until 16).map { bits ->
            val coreStopped = (bits and 1) != 0
            val vpnService = (bits and 2) != 0
            val revoked = (bits and 4) != 0
            val externalActive = (bits and 8) != 0
            StopRetirementCase(
                name = "coreStopped=$coreStopped vpnService=$vpnService revoked=$revoked external=$externalActive",
                coreStopped = coreStopped,
                vpnService = vpnService,
                revoked = revoked,
                externalActive = externalActive,
                expected = coreStopped && vpnService && !revoked && !externalActive,
            )
        }

        cases.forEach { case ->
            assertEquals(
                case.name,
                case.expected,
                shouldRetirePlatformVpnAfterCoreStop(
                    coreStopped = case.coreStopped,
                    vpnService = case.vpnService,
                    vpnOwnershipRevoked = case.revoked,
                    externalVpnActive = case.externalActive,
                ),
            )
        }
    }

    @Test
    fun `retirement network must carry the marker and satisfy the platform owner rule`() {
        val cases = (0 until 16).map { bits ->
            val vpnTransport = (bits and 1) != 0
            val ownerRequired = (bits and 2) != 0
            val ownerIsMarten = (bits and 4) != 0
            val markerAddress = (bits and 8) != 0
            CandidateCase(
                name = "vpn=$vpnTransport ownerRequired=$ownerRequired martenOwner=$ownerIsMarten marker=$markerAddress",
                vpnTransport = vpnTransport,
                ownerRequired = ownerRequired,
                ownerIsMarten = ownerIsMarten,
                markerAddress = markerAddress,
                expected = vpnTransport && markerAddress && (!ownerRequired || ownerIsMarten),
            )
        }

        cases.forEach { case ->
            assertEquals(
                case.name,
                case.expected,
                isMartenRetirementNetworkCandidate(
                    vpnTransport = case.vpnTransport,
                    ownerVerificationRequired = case.ownerRequired,
                    ownerIsMarten = case.ownerIsMarten,
                    hasRetirementAddress = case.markerAddress,
                ),
            )
        }
    }

    @Test
    fun `foreign VPN yields unless this exact generation owns the transfer window`() {
        val cases = listOf(
            YieldCase("no foreign VPN never forces yield", false, false, false, false, false),
            YieldCase("explicit pre-establish transfer may continue", true, true, false, false, false),
            YieldCase("explicit overlap already accepted may continue", true, false, true, true, false),
            YieldCase("stale ownership without overlap yields", true, false, true, false, true),
            YieldCase("unowned automatic generation yields", true, false, false, false, true),
            YieldCase("explicit request after own establish still needs the exact overlap", true, true, true, false, true),
        )

        cases.forEach { case ->
            assertEquals(
                case.name,
                case.expectedYield,
                shouldYieldForExternalVpnOwnership(
                    externalVpnActive = case.externalActive,
                    explicitUserStartPending = case.explicitPending,
                    vpnOwnershipWasEstablished = case.ownVpnEstablished,
                    explicitTakeoverOverlapAllowed = case.overlapAllowed,
                ),
            )
        }
    }

    @Test
    fun `takeover overlap is limited to a live exact generation and its preexisting foreign networks`() {
        val cases = listOf(
            OverlapCase("same generation accepts only its captured foreign set", true, 12L, 12L, 1_000L, 2_000L, setOf(3L, 4L), setOf(4L, 3L), true),
            OverlapCase("deadline boundary remains valid", true, 12L, 12L, 2_000L, 2_000L, setOf(3L), setOf(3L), true),
            OverlapCase("wrong generation cannot borrow the allowance", true, 12L, 13L, 1_000L, 2_000L, setOf(3L), setOf(3L), false),
            OverlapCase("expired overlap is rejected", true, 12L, 12L, 2_001L, 2_000L, setOf(3L), setOf(3L), false),
            OverlapCase("new foreign network cannot join the captured set", true, 12L, 12L, 1_000L, 2_000L, setOf(3L, 4L, 5L), setOf(3L, 4L), false),
            OverlapCase("empty foreign set is never an overlap", true, 12L, 12L, 1_000L, 2_000L, emptySet(), emptySet(), false),
            OverlapCase("non-owned VPN cannot use another generation allowance", false, 12L, 12L, 1_000L, 2_000L, setOf(3L), setOf(3L), false),
        )

        cases.forEach { case ->
            assertEquals(
                case.name,
                case.expectedAllowed,
                isExplicitVpnTakeoverOverlapAllowed(
                    ownVpnActive = case.ownVpnActive,
                    currentGeneration = case.currentGeneration,
                    takeoverGeneration = case.takeoverGeneration,
                    nowElapsedRealtimeMs = case.nowMs,
                    takeoverDeadlineElapsedRealtimeMs = case.deadlineMs,
                    externalNetworkHandles = case.external,
                    preexistingExternalNetworkHandles = case.preexistingExternal,
                ),
            )
        }
    }

    private data class AdmissionCase(
        val name: String,
        val vpnMode: Boolean,
        val explicitStart: Boolean,
        val ownsVpn: Boolean,
        val visibilityKnown: Boolean,
        val anyVpnActive: Boolean,
        val externalVpnActive: Boolean,
        val expectedReject: Boolean,
    )

    private data class StopRetirementCase(
        val name: String,
        val coreStopped: Boolean,
        val vpnService: Boolean,
        val revoked: Boolean,
        val externalActive: Boolean,
        val expected: Boolean,
    )

    private data class CandidateCase(
        val name: String,
        val vpnTransport: Boolean,
        val ownerRequired: Boolean,
        val ownerIsMarten: Boolean,
        val markerAddress: Boolean,
        val expected: Boolean,
    )

    private data class YieldCase(
        val name: String,
        val externalActive: Boolean,
        val explicitPending: Boolean,
        val ownVpnEstablished: Boolean,
        val overlapAllowed: Boolean,
        val expectedYield: Boolean,
    )

    private data class OverlapCase(
        val name: String,
        val ownVpnActive: Boolean,
        val currentGeneration: Long,
        val takeoverGeneration: Long,
        val nowMs: Long,
        val deadlineMs: Long,
        val external: Set<Long>,
        val preexistingExternal: Set<Long>,
        val expectedAllowed: Boolean,
    )
}
