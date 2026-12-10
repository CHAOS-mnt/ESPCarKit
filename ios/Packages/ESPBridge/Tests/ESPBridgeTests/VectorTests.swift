// SPDX-License-Identifier: GPL-3.0-or-later
//
// Runs every section of the ESP32 firmware's vectors.json (snapshot in Resources/, see vectors.origin.txt)
// against the codec: frames both directions byte-exact (and, per `direction`, accepted by the engine or
// never produced), trailing bytes, short bodies (per `reason`), invalid streams, split / coalesced streams,
// and the §4.3 MACs.
import Foundation
import XCTest
@testable import ESPBridge

/// Builds the typed message a vector's `fields` describe (field names / encodings per tools/tests/README.md).
func expectedMessage(type rawType: Int, id: Int, fields f: JSONValue, file: StaticString = #filePath,
                     line: UInt = #line) throws -> BridgeMessage {
    func int(_ k: String) throws -> Int { try XCTUnwrap(f[k]?.int, "field \(k)", file: file, line: line) }
    func u8(_ k: String) throws -> UInt8 { UInt8(try int(k)) }
    func u16(_ k: String) throws -> UInt16 { UInt16(try int(k)) }
    func bytes(_ k: String) throws -> [UInt8] { try XCTUnwrap(f[k]?.bytes, "field \(k)", file: file, line: line) }
    func str(_ k: String) throws -> String { try XCTUnwrap(f[k]?.string, "field \(k)", file: file, line: line) }
    func bd(_ k: String) throws -> BDAddr { try XCTUnwrap(BDAddr(string: try str(k)), "addr \(k)", file: file, line: line) }
    let rid = UInt16(id)
    let t = BridgeMessageType(UInt8(rawType))
    switch t {
    case .ping: return .ping(id: rid, payload: Data(try bytes("payload")))
    case .pong: return .pong(id: rid, payload: Data(try bytes("payload")))
    case .data: return .data(sessionID: rid, payload: Data(try bytes("payload")))
    case .hello:
        return .hello(HelloMessage(minVersion: try u8("min_version"), maxVersion: try u8("max_version"),
                                   clientNonce: try bytes("client_nonce"), name: try str("name")))
    case .helloAck:
        let fw = try XCTUnwrap(f["fw_version"]?.array?.compactMap { $0.int }.map(UInt8.init))
        return .helloAck(HelloAckMessage(version: try u8("version"), flags: try u8("flags"),
                                         maxPayload: try u16("max_payload"), idleTimeoutSeconds: try u16("idle_timeout_s"),
                                         firmwareVersion: .init(fw[0], fw[1], fw[2]),
                                         serverNonce: try bytes("server_nonce"), name: try str("name")))
    case .pairRequest: return .pairRequest(PairPublicKeyBody(publicKey: try bytes("public_key")))
    case .pairResponse: return .pairResponse(PairPublicKeyBody(publicKey: try bytes("public_key")))
    case .auth: return .auth(AuthMACBody(mac: try bytes("mac")))
    case .authOk: return .authOk(AuthMACBody(mac: try bytes("mac")))
    case .error:
        return .error(BridgeErrorMessage(code: BridgeErrorCode(try u16("code")), detail: try u16("detail"),
                                         message: try str("msg")))
    case .getStatus: return .command(id: rid, .getStatus)
    case .listBonds: return .command(id: rid, .listBonds)
    case .clearBonds: return .command(id: rid, .clearBonds)
    case .rfcommConnect:
        let mode = try int("mode")
        let uuid = try XCTUnwrap(UUID(uuidString: try str("uuid")))
        return .command(id: rid, .rfcommConnect(address: try bd("addr"),
                                                mode: mode == 0 ? .channel(try u8("channel")) : .sdp(uuid)))
    case .rfcommDisconnect: return .command(id: rid, .rfcommDisconnect(sessionID: try u16("session_id")))
    case .btDisconnect: return .command(id: rid, .btDisconnect(address: try bd("addr")))
    case .deleteBond: return .command(id: rid, .deleteBond(address: try bd("addr")))
    case .setPairingMode:
        let flags = try int("flags")
        return .command(id: rid, .setPairingMode(enable: flags & 1 != 0, hostConfirms: flags & 2 != 0,
                                                 timeoutSeconds: try u16("timeout_s")))
    case .setConnectable: return .command(id: rid, .setConnectable(try int("enable") != 0))
    case .pairingReply: return .command(id: rid, .pairingReply(address: try bd("addr"), accept: try int("accept") != 0))
    case .response:
        return .response(id: rid, BridgeResponse(status: BridgeErrorCode(try u16("status")), detail: try u16("detail"),
                                                  body: try bytes("body")))
    case .bridgeReady: return .event(.bridgeReady(try expectedStatusBody(f, file: file, line: line)))
    case .btState:
        return .event(.btState(BTStateEvent(btState: BTControllerState(rawValue: try u8("bt_state")),
                                            flags: BridgeStatusFlags(rawValue: try u8("flags")),
                                            localAddress: try bd("local_addr"),
                                            pairingRemainingSeconds: try u16("pairing_remaining_s"))))
    case .aclConnected:
        return .event(.aclConnected(ACLConnectedEvent(address: try bd("addr"),
                                                      direction: BridgeLinkDirection(rawValue: try u8("direction")))))
    case .aclDisconnected:
        return .event(.aclDisconnected(ACLDisconnectedEvent(address: try bd("addr"), hciReason: try u8("hci_reason"))))
    case .pairingConfirmRequest:
        return .event(.pairingConfirmRequest(PairingConfirmRequestEvent(
            address: try bd("addr"), numericValue: UInt32(try int("numeric_value")), flags: try u8("flags"))))
    case .pairingComplete:
        return .event(.pairingComplete(PairingCompleteEvent(address: try bd("addr"), status: try u8("status"),
                                                            bonded: try int("bonded") != 0)))
    case .rfcommOpened:
        return .event(.rfcommOpened(RfcommOpenedEvent(sessionID: try u16("session_id"), address: try bd("addr"),
                                                      channel: try u8("channel"),
                                                      direction: BridgeLinkDirection(rawValue: try u8("direction")),
                                                      mtu: try u16("mtu"))))
    case .rfcommClosed:
        return .event(.rfcommClosed(RfcommClosedEvent(sessionID: try u16("session_id"),
                                                      reason: RfcommCloseReason(rawValue: try u8("reason")),
                                                      hciReason: try u8("hci_reason"))))
    case .rfcommConnectFailed:
        return .event(.rfcommConnectFailed(RfcommConnectFailedEvent(
            address: try bd("addr"), error: BridgeErrorCode(try u16("error")), btStatus: try u8("bt_status"),
            stage: RfcommConnectFailedEvent.Stage(rawValue: try u8("stage")))))
    case .inquiryStart: return .command(id: rid, .inquiryStart(duration: try u8("duration"), flags: try u8("flags")))
    case .inquiryCancel: return .command(id: rid, .inquiryCancel)
    case .inquiryResult:
        return .event(.inquiryResult(InquiryResultEvent(address: try bd("addr"), classOfDevice: UInt32(try int("cod")),
                                                        rssi: Int8(try int("rssi")), name: try str("name"))))
    case .inquiryComplete:
        return .event(.inquiryComplete(InquiryCompleteEvent(
            reason: InquiryCompleteEvent.Reason(rawValue: try u8("reason")), btStatus: try u8("bt_status"),
            reported: try u8("reported"), dropped: try u8("dropped"))))
    default:
        XCTFail("vector of unknown type \(rawType)", file: file, line: line)
        throw BridgeDecodeError.invalidField(t, "unknown")
    }
}

func expectedStatusBody(_ f: JSONValue, file: StaticString = #filePath, line: UInt = #line) throws -> BridgeStatusBody {
    func int(_ k: String) throws -> Int { try XCTUnwrap(f[k]?.int, "field \(k)", file: file, line: line) }
    func bd(_ k: String) throws -> BDAddr { try XCTUnwrap(f[k]?.string.flatMap(BDAddr.init(string:)), file: file, line: line) }
    return BridgeStatusBody(
        btState: BTControllerState(rawValue: UInt8(try int("bt_state"))),
        flags: BridgeStatusFlags(rawValue: UInt8(try int("flags"))), localAddress: try bd("local_addr"),
        bondCount: UInt8(try int("bond_count")), serverChannel: UInt8(try int("server_channel")),
        aclPeer: try bd("acl_peer"), sessionID: UInt16(try int("session_id")), rfcommPeer: try bd("rfcomm_peer"),
        rfcommChannel: UInt8(try int("rfcomm_channel")),
        rfcommDirection: BridgeLinkDirection(rawValue: UInt8(try int("rfcomm_direction"))),
        rfcommMTU: UInt16(try int("rfcomm_mtu")), uptimeSeconds: UInt32(try int("uptime_s")),
        freeHeap: UInt32(try int("free_heap")), minFreeHeap: UInt32(try int("min_free_heap")),
        rxBytes: UInt32(try int("rx_bytes")), txBytes: UInt32(try int("tx_bytes")),
        droppedBytes: UInt32(try int("dropped_bytes")), b2hUsed: UInt16(try int("b2h_used")),
        b2hCapacity: UInt16(try int("b2h_capacity")), h2bUsed: UInt16(try int("h2b_used")),
        h2bCapacity: UInt16(try int("h2b_capacity")), pairingRemainingSeconds: UInt16(try int("pairing_remaining_s")),
        wifiRSSI: Int8(try int("wifi_rssi")), name: try XCTUnwrap(f["name"]?.string))
}

final class VectorTests: XCTestCase {
    var vectors: JSONValue!

    override func setUpWithError() throws {
        vectors = try TestVectors.load()
        XCTAssertEqual(vectors["schema_version"]?.int, 1, "vectors.json schema changed; update the tests")
        XCTAssertEqual(vectors["protocol_version"]?.int, 1)
    }

    private func decodeSingleFrame(_ bytes: [UInt8], file: StaticString = #filePath, line: UInt = #line) throws -> BridgeFrame {
        var decoder = BridgeFrameDecoder()
        let out = decoder.feed(Data(bytes))
        XCTAssertNil(out.error, file: file, line: line)
        XCTAssertEqual(out.frames.count, 1, file: file, line: line)
        XCTAssertEqual(decoder.bufferedByteCount, 0, file: file, line: line)
        return try XCTUnwrap(out.frames.first, file: file, line: line)
    }

    func testEveryFrameVectorDecodesAndEncodesByteExact() throws {
        let frames = try XCTUnwrap(vectors["frames"]?.array)
        XCTAssertGreaterThanOrEqual(frames.count, 40)
        for v in frames {
            let name = v["name"]?.string ?? "?"
            let bytes = try XCTUnwrap(v["frame"]?.bytes, name)
            let type = try XCTUnwrap(v["type"]?.int, name)
            let id = try XCTUnwrap(v["id"]?.int, name)
            let frame = try decodeSingleFrame(bytes)
            XCTAssertEqual(Int(frame.type.rawValue), type, name)
            XCTAssertEqual(Int(frame.id), id, name)
            XCTAssertEqual(frame.flags, 0, name)
            XCTAssertEqual(v["type_name"]?.string, frame.type.name, name)

            let expected = try expectedMessage(type: type, id: id, fields: try XCTUnwrap(v["fields"], name))
            // Decode direction.
            XCTAssertEqual(try BridgeMessage(frame: frame), expected, name)
            // Encode direction (byte-exact).
            XCTAssertEqual(expected.frame().encoded().hex, bytes.hex, name)

            // Structured RESPONSE bodies.
            if let bodyType = v["body_type"]?.string, case .response(_, let response) = expected {
                let bf = try XCTUnwrap(v["body_fields"], name)
                switch bodyType {
                case "STATUS_BODY":
                    let status = try BridgeStatusBody(body: response.body, type: .response)
                    XCTAssertEqual(status, try expectedStatusBody(bf), name)
                    XCTAssertEqual(status.encodeBody().hex, response.body.hex, name)
                case "BOND_LIST":
                    let bonds = try BondEntry.decodeList(response.body)
                    let want = try XCTUnwrap(bf["bonds"]?.array).map {
                        BondEntry(address: BDAddr(string: $0["addr"]!.string!)!, linkKeyType: UInt8($0["link_key_type"]!.int!))
                    }
                    XCTAssertEqual(bonds, want, name)
                    XCTAssertEqual(BondEntry.encodeList(bonds).hex, response.body.hex, name)
                default:
                    XCTFail("unknown body_type \(bodyType)")
                }
            }
        }
    }

    func testEveryMessageTypeHasAVector() throws {
        let types = Set(try XCTUnwrap(vectors["frames"]?.array).compactMap { $0["type"]?.int })
        for t in BridgeMessageType.allKnown {
            XCTAssertTrue(types.contains(Int(t.rawValue)), "no vector for \(t.name)")
        }
    }

    func testAuthVectorMACsAndFrames() throws {
        let a = try XCTUnwrap(vectors["auth"])
        let psk = try XCTUnwrap(a["psk"]?.string)
        XCTAssertEqual(BridgeAuth.pskBytes(psk).hex, a["psk_hex"]?.string)
        XCTAssertEqual(Array(a["label_host"]!.string!.utf8), BridgeProtocol.authLabelHost)
        XCTAssertEqual(Array(a["label_bridge"]!.string!.utf8), BridgeProtocol.authLabelBridge)
        let cn = try XCTUnwrap(a["client_nonce"]?.bytes), sn = try XCTUnwrap(a["server_nonce"]?.bytes)
        let host = BridgeAuth.macHost(psk: BridgeAuth.pskBytes(psk), clientNonce: cn, serverNonce: sn)
        let bridge = BridgeAuth.macBridge(psk: BridgeAuth.pskBytes(psk), clientNonce: cn, serverNonce: sn)
        XCTAssertEqual(host.hex, a["mac_host"]?.string)
        XCTAssertEqual(bridge.hex, a["mac_bridge"]?.string)
        XCTAssertTrue(BridgeAuth.verifyBridge(mac: bridge, psk: BridgeAuth.pskBytes(psk), clientNonce: cn, serverNonce: sn))
        XCTAssertFalse(BridgeAuth.verifyBridge(mac: host, psk: BridgeAuth.pskBytes(psk), clientNonce: cn, serverNonce: sn))
        XCTAssertEqual(BridgeMessage.auth(AuthMACBody(mac: host)).frame().encoded().hex, a["auth_frame"]?.string)
        XCTAssertEqual(BridgeMessage.authOk(AuthMACBody(mac: bridge)).frame().encoded().hex, a["auth_ok_frame"]?.string)
    }

    func testTrailingBytesAreIgnored() throws {
        let entries = try XCTUnwrap(vectors["trailing_bytes"]?.array)
        XCTAssertFalse(entries.isEmpty)
        for v in entries {
            let name = v["name"]!.string!
            let frame = try decodeSingleFrame(try XCTUnwrap(v["frame"]?.bytes))
            let expected = try expectedMessage(type: v["type"]!.int!, id: v["id"]!.int!, fields: v["fields"]!)
            XCTAssertEqual(try BridgeMessage(frame: frame), expected, name)
            // The encoding of the decoded message is the frame without the trailing bytes.
            XCTAssertLessThan(expected.frame().encodedCount, frame.encodedCount, name)
        }
    }

    /// `reason` (tools/tests/README.md): `too_short` = shorter than `min_length`; `field_overrun` = a
    /// length-prefixed field (string / bond list) runs past the end, the payload itself may be ≥ `min_length`.
    func testShortBodiesAreRejected() throws {
        let entries = try XCTUnwrap(vectors["short_bodies"]?.array)
        XCTAssertFalse(entries.isEmpty)
        var reasons: [String: Int] = [:]
        for v in entries {
            let name = v["name"]!.string!
            let type = BridgeMessageType(UInt8(v["type"]!.int!))
            let payload = try XCTUnwrap(v["payload"]?.bytes)
            let minimum = try XCTUnwrap(v["min_length"]?.int)
            let reason = try XCTUnwrap(v["reason"]?.string, "\(name): no reason")
            reasons[reason, default: 0] += 1
            switch reason {
            case "too_short": XCTAssertLessThan(payload.count, minimum, name)
            case "field_overrun": XCTAssertGreaterThanOrEqual(payload.count, minimum, name)
            default: XCTFail("\(name): unknown reason \(reason)")
            }
            if let commandMin = BridgeCommand.minimumLength(of: type) { XCTAssertEqual(commandMin, minimum, name) }

            if v["body_type"]?.string == "BOND_LIST" {
                XCTAssertEqual(reason, "field_overrun", name)
                let response = try BridgeResponse(body: payload)   // the RESPONSE header itself is fine
                XCTAssertThrowsError(try BondEntry.decodeList(response.body), name) { error in
                    guard case .tooShort(_, let needed, let got)? = error as? BridgeDecodeError else {
                        return XCTFail("\(name): \(error)")
                    }
                    XCTAssertGreaterThan(needed, got, name)
                }
                continue
            }
            XCTAssertThrowsError(try BridgeMessage(frame: BridgeFrame(type: type, payload: Data(payload))), name) { error in
                guard case let .tooShort(t, needed, got)? = error as? BridgeDecodeError else {
                    return XCTFail("\(name): \(error)")
                }
                XCTAssertEqual(t, type, name)
                XCTAssertEqual(got, payload.count, name)
                if reason == "too_short" {
                    // Rejected by the documented minimum itself, not by some later field read.
                    XCTAssertEqual(needed, minimum, name)
                } else {
                    // Rejected by the overrunning field, which reaches beyond the minimum and the payload.
                    XCTAssertGreaterThan(needed, minimum, name)
                    XCTAssertGreaterThan(needed, payload.count, name)
                }
            }
        }
        XCTAssertGreaterThan(reasons["too_short"] ?? 0, 0)
        XCTAssertGreaterThan(reasons["field_overrun"] ?? 0, 0)
    }

    /// §2: a too-short event is ignored (no state change, link stays up); a too-short RESPONSE fails its
    /// command with `.malformedResponse` without killing the link.
    func testShortBodiesFromTheBridgeAreIgnoredByTheEngine() throws {
        for v in try XCTUnwrap(vectors["short_bodies"]?.array) {
            let name = v["name"]!.string!
            let type = BridgeMessageType(UInt8(v["type"]!.int!))
            let payload = Data(try XCTUnwrap(v["payload"]?.bytes))
            guard type.isEvent || type == .response else { continue }   // H→B / handshake-only types
            let m = ManualLink()
            m.handshake(idle: 0)
            let before = m.engine.state
            if type.isEvent {
                m.receive(.unknown(BridgeFrame(type: type, payload: payload)))
                XCTAssertEqual(m.engine.counters.ignoredFrames, 1, name)
                XCTAssertEqual(m.engine.state, before, name)
            } else {
                var result: Result<[BondEntry], BridgeCommandError>?
                m.engine.listBonds(now: m.now) { result = $0 }
                m.receive(.unknown(BridgeFrame(type: .response, id: m.lastID(.listBonds)!, payload: payload)))
                guard case .failure(.malformedResponse)? = result else { return XCTFail("\(name): \(String(describing: result))") }
            }
            XCTAssertNil(m.linkClosed, name)
            XCTAssertEqual(m.engine.phase, .ready, name)
            XCTAssertEqual(m.engine.rfcommState, .idle, name)
        }
    }

    /// `direction` (tools/tests/README.md): which side sends a frame. Every B2H / both vector is accepted by a
    /// READY engine without killing the link (ERROR, being fatal by definition, closes it with its code).
    func testEveryBridgeToHostVectorIsAcceptedWhileReady() throws {
        var directions: Set<String> = []
        for v in try XCTUnwrap(vectors["frames"]?.array) {
            let name = v["name"]!.string!
            let direction = try XCTUnwrap(v["direction"]?.string, name)
            directions.insert(direction)
            XCTAssertTrue(["H2B", "B2H", "both", "none"].contains(direction), "\(name): \(direction)")
            guard direction == "B2H" || direction == "both" else { continue }
            let m = ManualLink()
            m.handshake(idle: 0)
            m.receiveRaw(try XCTUnwrap(v["frame"]?.bytes))
            if v["type"]?.int == Int(BridgeMessageType.error.rawValue) {
                let expected = try expectedMessage(type: v["type"]!.int!, id: v["id"]!.int!, fields: v["fields"]!)
                guard case .error(let e) = expected else { return XCTFail(name) }
                XCTAssertEqual(m.linkClosed, .bridgeError(e), name)
            } else {
                XCTAssertNil(m.linkClosed, name)
                XCTAssertEqual(m.engine.phase, .ready, name)
            }
        }
        XCTAssertEqual(directions, ["H2B", "B2H", "both", "none"])
    }

    /// `direction: none` (e.g. `data_empty`, §8.1): no side may send it; a receiver parses and ignores it.
    /// The other `none` vector, `hello_ack_reserved_flags` (pairing addition), is covered by
    /// `PairingVectorTests.testReservedHelloAckFlagsAreIgnored`.
    func testDirectionNoneFramesAreIgnoredAndNeverProduced() throws {
        let none = try XCTUnwrap(vectors["frames"]?.array).filter {
            $0["direction"]?.string == "none" && $0["name"]?.string != "hello_ack_reserved_flags"
        }
        XCTAssertFalse(none.isEmpty)
        for v in none {
            let name = v["name"]!.string!
            let frame = try decodeSingleFrame(try XCTUnwrap(v["frame"]?.bytes))
            XCTAssertEqual(frame.type, .data, "\(name): only empty DATA is expected to be 'none'")
            XCTAssertTrue(frame.payload.isEmpty, name)
            let m = ManualLink()
            m.handshake(idle: 0)
            m.receive(.event(.rfcommOpened(RfcommOpenedEvent(sessionID: frame.id, address: Fixed.phone, channel: 1,
                                                             direction: .incoming, mtu: 990))))
            m.clear()
            m.receiveRaw(try XCTUnwrap(v["frame"]?.bytes))
            XCTAssertTrue(m.events.isEmpty, "\(name): ignored, \(m.events)")
            XCTAssertEqual(m.engine.counters.droppedDataFrames, 0, name)
            XCTAssertNil(m.linkClosed, name)
            // …and the Host never produces it.
            XCTAssertEqual(m.engine.send(Data(), now: m.now), .rejected(.empty), name)
            XCTAssertTrue(m.written(.data).isEmpty, name)
        }
    }

    /// The inquiry additions (§5.11, §6.9, §6.10, §11.12–§11.14) are in the snapshot and mean what the
    /// spec says (the generic tests above check them byte for byte; this pins the decoded meaning).
    func testInquiryVectors() throws {
        func entries(_ section: String) throws -> [String: JSONValue] {
            var out: [String: JSONValue] = [:]
            for v in try XCTUnwrap(vectors[section]?.array) {
                if let name = v["name"]?.string, name.hasPrefix("inquiry_") { out[name] = v }
            }
            return out
        }
        let frames = try entries("frames")
        XCTAssertEqual(Set(frames.keys), ["inquiry_start", "inquiry_cancel", "inquiry_result", "inquiry_complete",
                                          "inquiry_complete_cancelled"])
        XCTAssertEqual(Set(try entries("trailing_bytes").keys), ["inquiry_result_trailing"])
        XCTAssertEqual(Set(try entries("short_bodies").keys), ["inquiry_start_short", "inquiry_result_short",
                                                               "inquiry_complete_short", "inquiry_result_name_truncated"])

        func decode(_ name: String) throws -> BridgeMessage {
            try BridgeMessage(frame: try decodeSingleFrame(try XCTUnwrap(frames[name]?["frame"]?.bytes)))
        }
        XCTAssertEqual(try decode("inquiry_start"), .command(id: 9, .inquiryStart(duration: 8, flags: 0)))
        XCTAssertEqual(try decode("inquiry_cancel"), .command(id: 10, .inquiryCancel))
        guard case .event(.inquiryResult(let r)) = try decode("inquiry_result") else { return XCTFail("inquiry_result") }
        XCTAssertEqual(r.address, addr("5C:F7:E6:12:34:56"))
        XCTAssertEqual(r.classOfDevice, 0x5A020C)
        XCTAssertTrue(r.isPhone)
        XCTAssertEqual(r.rssiDBm, -60)
        XCTAssertEqual(r.name, "小明的iPhone")
        guard case .event(.inquiryComplete(let c)) = try decode("inquiry_complete_cancelled") else {
            return XCTFail("inquiry_complete_cancelled")
        }
        XCTAssertEqual(c, InquiryCompleteEvent(reason: .cancelled, btStatus: 0, reported: 255, dropped: 255))
    }

    func testInvalidStreamsAreFatal() throws {
        let entries = try XCTUnwrap(vectors["invalid_streams"]?.array)
        for v in entries {
            let name = v["name"]!.string!
            let bytes = try XCTUnwrap(v["bytes"]?.bytes)
            let code = BridgeErrorCode(UInt16(v["error_code"]!.int!))
            XCTAssertEqual(code.name, v["error"]?.string, name)
            let before = v["frames_before_error"]?.int ?? 0
            // All at once.
            var d1 = BridgeFrameDecoder()
            let out = d1.feed(Data(bytes))
            XCTAssertEqual(out.frames.count, before, name)
            XCTAssertEqual(out.error?.code, code, name)
            // One byte at a time.
            var d2 = BridgeFrameDecoder()
            var frames = 0
            var error: BridgeFramingError?
            for b in bytes {
                let o = d2.feed(Data([b]))
                frames += o.frames.count
                if let e = o.error { error = e; break }
            }
            XCTAssertEqual(frames, before, name)
            XCTAssertEqual(error?.code, code, name)
            // Sticky.
            XCTAssertEqual(d2.feed(hexData("454205000001000461626364")).error?.code, code, name)
        }
    }

    func testStreamsGiveSameFramesWholeAndBytewise() throws {
        for v in try XCTUnwrap(vectors["streams"]?.array) {
            let name = v["name"]!.string!
            let bytes = try XCTUnwrap(v["bytes"]?.bytes)
            let want = try XCTUnwrap(v["frames"]?.array).map {
                BridgeFrame(type: BridgeMessageType(UInt8($0["type"]!.int!)), id: UInt16($0["id"]!.int!),
                            payload: Data($0["payload"]!.bytes!))
            }
            var whole = BridgeFrameDecoder()
            XCTAssertEqual(whole.feed(Data(bytes)), .init(frames: want, error: nil), name)
            var bytewise = BridgeFrameDecoder()
            var got: [BridgeFrame] = []
            for b in bytes { got += bytewise.feed(Data([b])).frames }
            XCTAssertEqual(got, want, name)
        }
    }
}

/// The hex examples of BRIDGE_PROTOCOL.md §11, typed in independently of vectors.json.
final class SpecSection11Tests: XCTestCase {
    private func assertRoundTrip(_ message: BridgeMessage, _ hex: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let bytes = hexBytes(hex)
        XCTAssertEqual(message.frame().encoded().hex, bytes.hex, "encode", file: file, line: line)
        var d = BridgeFrameDecoder()
        let out = d.feed(Data(bytes))
        XCTAssertNil(out.error, file: file, line: line)
        XCTAssertEqual(try BridgeMessage(frame: try XCTUnwrap(out.frames.first)), message, "decode", file: file, line: line)
    }

    func testSection11Examples() throws {
        try assertRoundTrip(.ping(id: 1, payload: Data("abcd".utf8)), "45 42 05 00 00 01 00 04   61 62 63 64")
        try assertRoundTrip(.pong(id: 1, payload: Data("abcd".utf8)), "45 42 06 00 00 01 00 04   61 62 63 64")
        try assertRoundTrip(.hello(HelloMessage(minVersion: 1, maxVersion: 1, clientNonce: Fixed.clientNonce, name: "py")), """
            45 42 01 00 00 00 00 1b
            45 42 52 47  01 01  00 00
            00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f
            02  70 79
            """)
        try assertRoundTrip(.helloAck(HelloAckMessage(version: 1, flags: 1, maxPayload: 4096, idleTimeoutSeconds: 15,
                                                      firmwareVersion: .init(0, 1, 0), serverNonce: Fixed.serverNonce,
                                                      name: "ESP32 Bridge")), """
            45 42 02 00 00 00 00 27
            01  01  10 00  00 0f  00 01 00  00
            f0 f1 f2 f3 f4 f5 f6 f7 f8 f9 fa fb fc fd fe ff
            0c  45 53 50 33 32 20 42 72 69 64 67 65
            """)
        try assertRoundTrip(.command(id: 7, .rfcommConnect(address: Fixed.phone, mode: .sdp(BridgeProtocol.iAP2ServiceUUID))), """
            45 42 21 00 00 07 00 18
            aa bb cc dd ee ff  01  00
            00 00 00 00 de ca fa de de ca de af de ca ca fe
            """)
        try assertRoundTrip(.response(id: 7, BridgeResponse(status: .ok)), "45 42 30 00 00 07 00 04   00 00 00 00")
        try assertRoundTrip(.event(.rfcommOpened(RfcommOpenedEvent(sessionID: 3, address: Fixed.phone, channel: 1,
                                                                    direction: .outgoing, mtu: 990))), """
            45 42 46 00 00 00 00 0c
            00 03  aa bb cc dd ee ff  01  01  03 de
            """)
        try assertRoundTrip(.data(sessionID: 3, payload: hexData("ff 55 02 00 ee")), "45 42 50 00 00 03 00 05   ff 55 02 00 ee")
        try assertRoundTrip(.event(.rfcommClosed(RfcommClosedEvent(sessionID: 3, reason: .remote))),
                            "45 42 47 00 00 00 00 04   00 03 00 00")
        try assertRoundTrip(.error(BridgeErrorMessage(code: .authFailed, message: "bad mac")),
                            "45 42 0f 00 00 00 00 0c   01 03  00 00  07  62 61 64 20 6d 61 63")
        try assertRoundTrip(.command(id: 2, .setPairingMode(enable: true, hostConfirms: true, timeoutSeconds: 120)),
                            "45 42 24 00 00 02 00 03   03  00 78")
        // §11.12–§11.14 (inquiry).
        try assertRoundTrip(.command(id: 9, .inquiryStart(duration: 8, flags: 0)), "45 42 2a 00 00 09 00 02   08 00")
        try assertRoundTrip(.event(.inquiryResult(InquiryResultEvent(address: addr("5C:F7:E6:12:34:56"),
                                                                      classOfDevice: 0x5A020C, rssi: -60,
                                                                      name: "小明的iPhone"))), """
            45 42 49 00 00 00 00 1a
            5c f7 e6 12 34 56  5a 02 0c  c4
            0f  e5 b0 8f e6 98 8e e7 9a 84 69 50 68 6f 6e 65
            """)
        try assertRoundTrip(.event(.inquiryComplete(InquiryCompleteEvent(reason: .timeElapsed, btStatus: 0, reported: 3,
                                                                          dropped: 0))),
                            "45 42 4a 00 00 00 00 04   00 00 03 00")
    }

    func testSection11_11SplitAndCoalesced() {
        let stream = hexBytes("45 42 05 00 00 01 00 04 61 62 63 64 45 42 50 00 00 03 00 02 ff 55")
        let want = [BridgeFrame(type: .ping, id: 1, payload: Data("abcd".utf8)),
                    BridgeFrame(type: .data, id: 3, payload: hexData("ff55"))]
        var d = BridgeFrameDecoder()
        XCTAssertEqual(d.feed(Data(stream)).frames, want)
        var d2 = BridgeFrameDecoder()
        XCTAssertEqual(stream.flatMap { d2.feed(Data([$0])).frames }, want)
    }

    func testSection11_4AuthMACs() {
        let psk = BridgeAuth.pskBytes(Fixed.psk)
        XCTAssertEqual(psk.hex, "746573742d70736b")
        XCTAssertEqual(BridgeAuth.macHost(psk: psk, clientNonce: Fixed.clientNonce, serverNonce: Fixed.serverNonce).hex,
                       "41918f07af50e245a035fd6d883e312b8da1953c4488c5dea2130a55412587c8")
        XCTAssertEqual(BridgeAuth.macBridge(psk: psk, clientNonce: Fixed.clientNonce, serverNonce: Fixed.serverNonce).hex,
                       "2b9b01c71ff99f0ef9f787f470dc5aa705d8a9ce5426de33ebf8e7d57086f3d4")
    }
}
