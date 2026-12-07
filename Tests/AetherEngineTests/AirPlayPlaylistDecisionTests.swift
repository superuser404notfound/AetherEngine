import Foundation
import Testing
@testable import AetherEngine

struct AirPlayPlaylistDecisionTests {

    @Test("#227: an SDR source keeps its master, so its subtitle renditions travel")
    func sdrKeepsMaster() {
        #expect(AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: true, sourceIsHDR: false) == .master)
    }

    @Test("#227: an HDR source is offered the master; a receiver in HDR mode can take it")
    func hdrIsOfferedTheMaster() {
        #expect(AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: true, sourceIsHDR: true) == .master)
    }

    @Test("#227: a receiver that already refused an HDR master is not made to wait again")
    func refusingReceiverGoesStraightToMedia() {
        #expect(AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: true, sourceIsHDR: true, receiverRefusedHDRMaster: true) == .media)
        // The memory is about HDR only; an SDR master was never the problem.
        #expect(AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: true, sourceIsHDR: false, receiverRefusedHDRMaster: true) == .master)
    }

    @Test("A session already on the media playlist has no master to hand over")
    func mediaSessionStaysMedia() {
        #expect(AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: false, sourceIsHDR: false) == .media)
        #expect(AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: false, sourceIsHDR: true) == .media)
    }

    @Test("Only the media playlist is without subtitle renditions")
    func renditionCarriers() {
        #expect(AirPlayPlaylistDecision.carriesSubtitleRenditions(.master))
        #expect(!AirPlayPlaylistDecision.carriesSubtitleRenditions(.media))
    }

    @Test("#86: the rewrite swaps the loopback host for the LAN IP and keeps the port")
    func rewritesHostKeepsPort() throws {
        let base = try #require(URL(string: "http://127.0.0.1:52341/master.m3u8"))
        let url = try #require(AirPlayPlaylistDecision.receiverURL(
            base: base, lanIP: "192.168.8.166", playlist: .master))
        #expect(url.absoluteString == "http://192.168.8.166:52341/master.m3u8")
    }

    @Test("#227: the media choice forces the media path")
    func mediaChoiceForcesPath() throws {
        let base = try #require(URL(string: "http://127.0.0.1:52341/master.m3u8"))
        let media = try #require(AirPlayPlaylistDecision.receiverURL(
            base: base, lanIP: "192.168.8.166", playlist: .media))
        #expect(media.absoluteString == "http://192.168.8.166:52341/media.m3u8")
    }

    @Test("The session token in front of the playlist name survives the media rewrite")
    func mediaRewriteKeepsSessionToken() throws {
        // The server refuses any path without its token, so overwriting the whole path here
        // would hand the receiver an address that 404s.
        let base = try #require(URL(string: "http://127.0.0.1:52341/9f2c/master.m3u8"))
        let media = try #require(AirPlayPlaylistDecision.receiverURL(
            base: base, lanIP: "192.168.8.166", playlist: .media))
        #expect(media.absoluteString == "http://192.168.8.166:52341/9f2c/media.m3u8")
    }

    @Test("#227: rewriting the media URL again (the fallback path) is idempotent")
    func mediaRewriteIsIdempotent() throws {
        let base = try #require(URL(string: "http://127.0.0.1:52341/media.m3u8"))
        let url = try #require(AirPlayPlaylistDecision.receiverURL(
            base: base, lanIP: "192.168.8.166", playlist: .media))
        #expect(url.absoluteString == "http://192.168.8.166:52341/media.m3u8")
    }

    @Test("#86: the loopback session reloads on both edges of a route change")
    func loopbackSessionReloadsOnBothEdges() {
        #expect(AirPlayPlaylistDecision.routeChangeNeedsReload(
            isRemoteHLSBypass: false, bypassServesLoopbackOrigin: false))
    }

    @Test("#316: a bypass standing on its own loopback origin reloads, or the receiver is handed 127.0.0.1")
    func bypassOnLoopbackOriginReloads() {
        #expect(AirPlayPlaylistDecision.routeChangeNeedsReload(
            isRemoteHLSBypass: true, bypassServesLoopbackOrigin: true))
    }

    @Test("A bypass playing the origin directly is receiver-reachable and must not reload")
    func bypassOnOriginDoesNotReload() {
        #expect(!AirPlayPlaylistDecision.routeChangeNeedsReload(
            isRemoteHLSBypass: true, bypassServesLoopbackOrigin: false))
    }

    @Test("#526: a live session on a forward-only source swaps its item, as its rebuild is refused")
    func forwardOnlyLiveSessionSwapsItsItem() {
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: true,
            isCustomSource: true, customSourceIsSeekable: false, toWirelessReceiver: false) == .swapItem)
    }

    @Test("A sequential origin swaps its item; every session that can be reopened where it is is rebuilt")
    func otherSessionsKeepTheirHop() {
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: true, isLive: false,
            isCustomSource: false, customSourceIsSeekable: false, toWirelessReceiver: false) == .swapItem)
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: false,
            isCustomSource: false, customSourceIsSeekable: false, toWirelessReceiver: false) == .rebuild)
        // A seekable custom source rebuilds on its retained reader.
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: true,
            isCustomSource: true, customSourceIsSeekable: true, toWirelessReceiver: false) == .rebuild)
        // A live URL source rebuilds and rejoins at the edge.
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: true,
            isCustomSource: false, customSourceIsSeekable: false, toWirelessReceiver: false) == .rebuild)
    }

    @Test("AE#1150: an on-demand session going onto a receiver swaps its item instead of reopening the source")
    func onDemandSessionSwapsOntoReceiver() {
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: false,
            isCustomSource: false, customSourceIsSeekable: false, toWirelessReceiver: true) == .swapItem)
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: false,
            isCustomSource: true, customSourceIsSeekable: true, toWirelessReceiver: true) == .swapItem)
    }

    @Test("AE#1213: the way back swaps to the device's own item when the session went onto the receiver by a swap")
    func wayBackSwapsToTheLocalItem() {
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: false,
            isCustomSource: false, customSourceIsSeekable: false,
            toWirelessReceiver: false, hasLocalItem: true) == .swapItem)
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: false,
            isCustomSource: true, customSourceIsSeekable: true,
            toWirelessReceiver: false, hasLocalItem: true) == .swapItem)
        // A live session rejoins at the edge whatever it played before.
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: true,
            isCustomSource: false, customSourceIsSeekable: false,
            toWirelessReceiver: false, hasLocalItem: true) == .rebuild)
    }

    @Test("AE#1213 review: the remembered item is the way back only while the session serves the same playlist")
    func localItemOnlyWhileTheSamePlaylistIsServed() {
        #expect(AirPlayPlaylistDecision.localItemStillServed(rememberedMaster: true, servingMasterNow: true))
        #expect(AirPlayPlaylistDecision.localItemStillServed(rememberedMaster: false, servingMasterNow: false))
        // The receiver refused the master and the session fell back to media: rebuild.
        #expect(!AirPlayPlaylistDecision.localItemStillServed(rememberedMaster: true, servingMasterNow: false))
        #expect(!AirPlayPlaylistDecision.localItemStillServed(rememberedMaster: nil, servingMasterNow: true))
        #expect(!AirPlayPlaylistDecision.localItemStillServed(rememberedMaster: true, servingMasterNow: nil))
    }

    @Test("AE#1150: the way back of a session built for the receiver and a live URL session onto a receiver still rebuild")
    func backToDeviceAndLiveStillRebuild() {
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: false,
            isCustomSource: false, customSourceIsSeekable: false, toWirelessReceiver: false) == .rebuild)
        #expect(AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: false, isLive: true,
            isCustomSource: false, customSourceIsSeekable: false, toWirelessReceiver: true) == .rebuild)
    }

    @Test("AE#1150: a segment fetched by the receiver or a moving clock means it started")
    func receiverStarted() {
        #expect(AirPlayPlaylistDecision.receiverStart(
            elapsed: 0.25, clockAdvanced: 0, receiverFetchedSegment: true,
            pausedAgainstIntentFor: 0, deadline: 5) == .started)
        #expect(AirPlayPlaylistDecision.receiverStart(
            elapsed: 0.75, clockAdvanced: 0.5, receiverFetchedSegment: false,
            pausedAgainstIntentFor: 0, deadline: 5) == .started)
        // Started wins over a pause that had already run past the grace.
        #expect(AirPlayPlaylistDecision.receiverStart(
            elapsed: 6, clockAdvanced: 0, receiverFetchedSegment: true,
            pausedAgainstIntentFor: 3, deadline: 5) == .started)
    }

    @Test("AE#1150: a pause against the play intent past the grace, with nothing fetched, is a refusal")
    func pauseAgainstIntentIsRefusal() {
        #expect(AirPlayPlaylistDecision.receiverStart(
            elapsed: 2.75, clockAdvanced: 0.04, receiverFetchedSegment: false,
            pausedAgainstIntentFor: 2.5, deadline: 5) == .refused)
        #expect(AirPlayPlaylistDecision.receiverStart(
            elapsed: 2.5, clockAdvanced: 0.04, receiverFetchedSegment: false,
            pausedAgainstIntentFor: 2.25, deadline: 5) == .keepWatching)
    }

    @Test("AE#1150: without a pause the watchdog still calls it at the deadline")
    func deadlineStillApplies() {
        #expect(AirPlayPlaylistDecision.receiverStart(
            elapsed: 4.75, clockAdvanced: 0, receiverFetchedSegment: false,
            pausedAgainstIntentFor: 0, deadline: 5) == .keepWatching)
        #expect(AirPlayPlaylistDecision.receiverStart(
            elapsed: 5, clockAdvanced: 0, receiverFetchedSegment: false,
            pausedAgainstIntentFor: 0, deadline: 5) == .refused)
    }

    @Test("AE#1150: only another device counts as the receiver, never loopback or this device's own address")
    func receiverPeerExcludesThisDevice() {
        let own: Set<String> = ["127.0.0.1", "192.168.1.20", "fe80::1c2b:3a4d:5e6f:7081", "::1"]
        #expect(!HLSLocalServer.isReceiverPeer("127.0.0.1", ownAddresses: own))
        #expect(!HLSLocalServer.isReceiverPeer("127.0.0.5", ownAddresses: []))
        #expect(!HLSLocalServer.isReceiverPeer("::1", ownAddresses: []))
        #expect(!HLSLocalServer.isReceiverPeer("192.168.1.20", ownAddresses: own))
        #expect(!HLSLocalServer.isReceiverPeer("::ffff:192.168.1.20", ownAddresses: own))
        #expect(!HLSLocalServer.isReceiverPeer("fe80::1c2b:3a4d:5e6f:7081%en0", ownAddresses: own))
        #expect(HLSLocalServer.isReceiverPeer("192.168.1.31", ownAddresses: own))
    }

    @Test("AE#1150: this device's own addresses include loopback")
    func ownAddressesIncludeLoopback() {
        #expect(HLSLocalServer.ownIPAddresses().contains("127.0.0.1"))
    }

    @Test("AE#1217: a start lost on this side gives no verdict on the receiver")
    func failedItemIsNotARefusal() {
        // A reclaimed loopback server answers -1004: nothing fetched, the clock stands still, and that
        // read as a refusal of the playlist and of the transcode codec.
        #expect(!AirPlayPlaylistDecision.receiverStartIsJudgeable(itemFailed: true, sessionErrored: false))
        #expect(!AirPlayPlaylistDecision.receiverStartIsJudgeable(itemFailed: false, sessionErrored: true))
        #expect(AirPlayPlaylistDecision.receiverStartIsJudgeable(itemFailed: false, sessionErrored: false))
    }

    @Test("AE#1217: a torn-down player's false edge does not end AirPlay while the route holds")
    func teardownEdgeKeepsAirPlay() {
        #expect(AetherEngine.externalPlaybackEdgeIsTeardown(active: false, sessionMounted: false, wirelessRouteHolds: true))
        // A mounted session still takes the edge, so a receiver that really left reloads onto loopback.
        #expect(!AetherEngine.externalPlaybackEdgeIsTeardown(active: false, sessionMounted: true, wirelessRouteHolds: true))
        // The route left the receiver: the edge is the end of AirPlay.
        #expect(!AetherEngine.externalPlaybackEdgeIsTeardown(active: false, sessionMounted: false, wirelessRouteHolds: false))
        #expect(!AetherEngine.externalPlaybackEdgeIsTeardown(active: true, sessionMounted: false, wirelessRouteHolds: true))
    }

    @Test("macOS: the route holds while AirPlay is active on the player the picker routed")
    func macPlayerRouteHolds() {
        // Both kept alive, so the two identities cannot share an address.
        let players = (NSObject(), NSObject())
        let routed = ObjectIdentifier(players.0)
        let other = ObjectIdentifier(players.1)
        defer { withExtendedLifetime(players) {} }
        #expect(AetherEngine.playerRouteHolds(airPlayActive: true, routedPlayer: routed, hostPlayer: routed))
        // A host built anew plays through a player no picker has routed.
        #expect(!AetherEngine.playerRouteHolds(airPlayActive: true, routedPlayer: routed, hostPlayer: other))
        #expect(!AetherEngine.playerRouteHolds(airPlayActive: true, routedPlayer: routed, hostPlayer: nil))
        // The routed player is gone, or AirPlay ended on an edge the engine acted on.
        #expect(!AetherEngine.playerRouteHolds(airPlayActive: true, routedPlayer: nil, hostPlayer: routed))
        #expect(!AetherEngine.playerRouteHolds(airPlayActive: false, routedPlayer: routed, hostPlayer: routed))
    }

    @Test("AE#1217: in the background an HDR source goes to the receiver as the media playlist")
    func backgroundHDRGoesStraightToMedia() {
        // A refused master parks the player, and iOS refuses a start from the background.
        #expect(AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: true, sourceIsHDR: true, appInBackground: true) == .media)
        // SDR keeps its master and its subtitle renditions there.
        #expect(AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: true, sourceIsHDR: false, appInBackground: true) == .master)
        // A receiver that already started on an HDR master keeps it, renditions included.
        #expect(AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: true, sourceIsHDR: true, appInBackground: true,
            receiverAcceptedHDRMaster: true) == .master)
        // A refusal outranks an earlier start.
        #expect(AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: true, sourceIsHDR: true, receiverRefusedHDRMaster: true,
            appInBackground: true, receiverAcceptedHDRMaster: true) == .media)
    }
}
