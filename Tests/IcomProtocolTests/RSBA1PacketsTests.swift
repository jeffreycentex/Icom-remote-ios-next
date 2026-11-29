// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import IcomProtocol

@Suite("RS-BA1 Passcode & Wire Framing")
struct RSBA1PacketsTests {
    // MARK: - Passcode

    @Test("Passcode encodes known 'beer' fixture and zero-pads to 16 bytes")
    func passcodeBeerFixture() throws {
        let encoded = try Passcode.encode("beer")
        #expect(encoded.count == 16)
        #expect(Array(encoded.prefix(4)) == [0x2B, 0x3F, 0x55, 0x5C])
        #expect(Array(encoded.dropFirst(4)) == [UInt8](repeating: 0, count: 12))
    }

    @Test("Passcode encodes empty and max-length ASCII wrap-around strings")
    func passcodeBoundaries() throws {
        let empty = try Passcode.encode("")
        #expect(empty == Data(count: 16))

        let tilde16 = String(repeating: "~", count: 16)
        let encoded = try Passcode.encode(tilde16)
        #expect(encoded.count == 16)
        // Index 0: '~' (126) -> table[94] = 82; index 1: 127 -> wraps to 32 -> table[0] = 71
        #expect(encoded[0] == 82)
        #expect(encoded[1] == 71)
    }

    @Test("Passcode rejects >16 bytes, non-ASCII, and control characters")
    func passcodeValidationErrors() {
        #expect(throws: RadioClientError.self) {
            try Passcode.encode("12345678901234567")
        }
        #expect(throws: RadioClientError.self) {
            try Passcode.encode("café")
        }
        #expect(throws: RadioClientError.self) {
            try Passcode.encode("bad\npass")
        }
    }

    // MARK: - Outer Header & Control

    @Test("RSBA1OuterHeader round-trips and enforces length except 21B ping length==0 quirk")
    func outerHeaderParseAndEncode() {
        let header = RSBA1OuterHeader(
            length: 16,
            type: RSBA1Constants.pktTypeAreYouThere,
            sequence: 0x1234,
            senderID: 0xAABB_CCDD,
            receiverID: 0x1122_3344
        )
        let encoded = header.encode()
        #expect(encoded.count == 16)
        #expect(encoded.readU32LE(at: 0) == 16)
        #expect(encoded.readU16LE(at: 4) == 0x0003)
        #expect(encoded.readU16LE(at: 6) == 0x1234)
        #expect(encoded.readU32BE(at: 8) == 0xAABB_CCDD)
        #expect(encoded.readU32BE(at: 12) == 0x1122_3344)
        #expect(RSBA1OuterHeader.parse(encoded) == header)

        // Truncated packet fails
        #expect(RSBA1OuterHeader.parse(encoded.prefix(15)) == nil)

        // Length mismatch fails for non-ping
        var badLen = encoded
        badLen.writeU32LE(0, at: 0)
        #expect(RSBA1OuterHeader.parse(badLen) == nil)

        // 21-byte ping with length == 0 succeeds (kappanhang pkt7.go quirk)
        var pingQuirk = Data(count: 21)
        pingQuirk.writeU32LE(0, at: 0)
        pingQuirk.writeU16LE(RSBA1Constants.pktTypePing, at: 4)
        pingQuirk.writeU16LE(42, at: 6)
        pingQuirk.writeU32BE(0x1111_2222, at: 8)
        pingQuirk.writeU32BE(0x3333_4444, at: 12)
        let parsedQuirk = RSBA1OuterHeader.parse(pingQuirk)
        #expect(parsedQuirk?.length == 0)
        #expect(parsedQuirk?.type == RSBA1Constants.pktTypePing)
        #expect(parsedQuirk?.sequence == 42)

        // Slice safety (non-zero startIndex)
        let prefixed = Data([0xFF, 0xEE, 0xDD]) + encoded
        let slice = prefixed.dropFirst(3)
        #expect(RSBA1OuterHeader.parse(slice) == header)
    }

    @Test("Control packet encodes 16 bytes")
    func controlPacket() {
        let pkt = RSBA1Packet.control(
            type: RSBA1Constants.pktTypeDisconnect,
            sequence: 9,
            senderID: 0x0102_0304,
            receiverID: 0x0506_0708
        )
        #expect(pkt.count == 16)
        let hdr = RSBA1OuterHeader.parse(pkt)
        #expect(hdr?.type == 0x0005)
        #expect(hdr?.sequence == 9)
        #expect(hdr?.senderID == 0x0102_0304)
        #expect(hdr?.receiverID == 0x0506_0708)
    }

    // MARK: - Retransmit

    @Test("Retransmit uses 16B for single and 24B+ (never 20B) for multi/range")
    func retransmitEncoding() {
        let sid: UInt32 = 0x1000_0001
        let rid: UInt32 = 0x2000_0002

        #expect(RSBA1Packet.retransmitMissing([], senderID: sid, receiverID: rid).isEmpty)

        let single = RSBA1Packet.retransmitSingle(sequence: 0x0042, senderID: sid, receiverID: rid)
        #expect(single.count == 16)
        #expect(single.readU16LE(at: 4) == 0x0001)
        #expect(single.readU16LE(at: 6) == 0x0042)
        #expect(RSBA1Packet.retransmitMissing([0x0042], senderID: sid, receiverID: rid) == single)

        let multi2 = RSBA1Packet.retransmitMissing([10, 20], senderID: sid, receiverID: rid)
        #expect(multi2.count == 24)
        #expect(multi2.count != 20)
        #expect(multi2.readU16LE(at: 6) == 0)
        #expect(multi2.readU16LE(at: 16) == 10)
        #expect(multi2.readU16LE(at: 18) == 10)
        #expect(multi2.readU16LE(at: 20) == 20)
        #expect(multi2.readU16LE(at: 22) == 20)

        let rangeSame = RSBA1Packet.retransmitRange(first: 77, last: 77, senderID: sid, receiverID: rid)
        #expect(rangeSame.count == 16)
        #expect(rangeSame.readU16LE(at: 6) == 77)

        let rangeMulti = RSBA1Packet.retransmitRange(first: 77, last: 80, senderID: sid, receiverID: rid)
        #expect(rangeMulti.count == 24)
        #expect(rangeMulti.count != 20)
        #expect(rangeMulti.readU16LE(at: 16) == 77)
        #expect(rangeMulti.readU16LE(at: 18) == 80)
        #expect(rangeMulti.readU32LE(at: 20) == 0)
    }

    @Test("parseRetransmitRequests handles single, multi, wrap-around ranges, padding, deduplication, and 50-item cap")
    func parseRetransmitRequests() {
        let sid: UInt32 = 1
        let rid: UInt32 = 2

        let single = RSBA1Packet.retransmitSingle(sequence: 333, senderID: sid, receiverID: rid)
        #expect(RSBA1Packet.parseRetransmitRequests(single) == [333])

        let multi = RSBA1Packet.retransmitMissing([10, 20, 10, 30], senderID: sid, receiverID: rid)
        #expect(RSBA1Packet.parseRetransmitRequests(multi) == [10, 20, 30])

        let range = RSBA1Packet.retransmitRange(first: 0xFFFE, last: 0x0002, senderID: sid, receiverID: rid)
        #expect(RSBA1Packet.parseRetransmitRequests(range) == [0xFFFE, 0xFFFF, 0x0000, 0x0001, 0x0002])

        // Range (0, 0) at offset 16 must still yield 0; trailing (0, 0) at offset 20 is skipped.
        let zeroRange = RSBA1Packet.retransmitRange(first: 0, last: 0, senderID: sid, receiverID: rid)
        #expect(RSBA1Packet.parseRetransmitRequests(zeroRange) == [0])

        var paddedRange = RSBA1OuterHeader(length: 24, type: 1, sequence: 0, senderID: sid, receiverID: rid)
            .encode(totalLength: 24)
        paddedRange.writeU16LE(0, at: 16)
        paddedRange.writeU16LE(0, at: 18)
        paddedRange.writeU16LE(0, at: 20)
        paddedRange.writeU16LE(0, at: 22)
        #expect(RSBA1Packet.parseRetransmitRequests(paddedRange) == [0])

        let largeRange = RSBA1Packet.retransmitRange(first: 1, last: 200, senderID: sid, receiverID: rid)
        let parsedLarge = RSBA1Packet.parseRetransmitRequests(largeRange)
        #expect(parsedLarge.count == 50)
        #expect(parsedLarge.first == 1)
        #expect(parsedLarge.last == 50)

        let nonRetransmit = RSBA1Packet.control(type: 0, sequence: 1, senderID: sid, receiverID: rid)
        #expect(RSBA1Packet.parseRetransmitRequests(nonRetransmit).isEmpty)
    }

    // MARK: - Ping

    @Test("PingPacket round-trips and parses radio 21B length==0 quirk")
    func pingPacket() {
        let ping = RSBA1Packet.PingPacket(
            sequence: 55,
            senderID: 0x0102_0304,
            receiverID: 0x0506_0708,
            isReply: true,
            timeOrToken: 0xDEAD_BEEF
        )
        let encoded = ping.encode()
        #expect(encoded.count == 21)
        #expect(encoded.readU32LE(at: 0) == 21)
        #expect(encoded.readU16LE(at: 4) == 0x0007)
        #expect(encoded[16] == 1)
        #expect(encoded.readU32LE(at: 17) == 0xDEAD_BEEF)
        #expect(RSBA1Packet.PingPacket.parse(encoded) == ping)

        var quirkData = encoded
        quirkData.writeU32LE(0, at: 0)
        #expect(RSBA1Packet.PingPacket.parse(quirkData) == ping)
        #expect(RSBA1Packet.PingPacket.parse(encoded.prefix(20)) == nil)
    }

    // MARK: - Login & Token

    @Test("Login packet layout and LoginResponse parsing")
    func loginAndLoginResponse() throws {
        let user = try Passcode.encode("user1")
        let pass = try Passcode.encode("beer")
        let pkt = RSBA1Packet.login(
            senderID: 0x1111_2222,
            receiverID: 0x3333_4444,
            innerSeq: 0x0002,
            tokRequest: 0xABCD,
            encodedUsername: user,
            encodedPassword: pass,
            clientName: "0123456789ABCDEF" // 16 chars -> truncated to 15 + NUL at 0x6F
        )
        #expect(pkt.count == 128)
        #expect(pkt.readU32BE(at: 0x10) == 0x70)
        #expect(pkt[0x14] == 0x01)
        #expect(pkt[0x15] == 0x00)
        #expect(pkt.readU16BE(at: 0x16) == 0x0002)
        #expect(pkt.readU16LE(at: 0x1A) == 0xABCD)
        #expect(pkt.subdata(in: 0x40..<0x50) == user)
        #expect(pkt.subdata(in: 0x50..<0x60) == pass)
        #expect(pkt.readNullTerminatedASCII(in: 0x60..<0x70) == "0123456789ABCDE")
        #expect(pkt[0x6F] == 0x00)

        var resp = RSBA1OuterHeader(length: 96, type: 0, sequence: 1, senderID: 0x3333_4444, receiverID: 0x1111_2222)
            .encode(totalLength: 96)
        resp.writeU16LE(0xABCD, at: 0x1A)
        resp.writeU32LE(0xCAFE_BABE, at: 0x1C)
        resp.writeU32LE(0xFEFF_FFFF, at: 0x30)
        resp.writeBytes("FTTH".utf8, at: 0x40)

        let parsed = RSBA1Packet.LoginResponse.parse(resp)
        #expect(parsed?.senderID == 0x3333_4444)
        #expect(parsed?.receiverID == 0x1111_2222)
        #expect(parsed?.tokRequest == 0xABCD)
        #expect(parsed?.token == 0xCAFE_BABE)
        #expect(parsed?.isAuthFailure == true)
        #expect(parsed?.connectionType == "FTTH")

        resp.writeU32LE(0, at: 0x30)
        #expect(RSBA1Packet.LoginResponse.parse(resp)?.isAuthFailure == false)
    }

    @Test("TokenRequest layout and TokenResponse parsing")
    func tokenRequestAndResponse() {
        let req = RSBA1Packet.tokenRequest(
            senderID: 0x1111_2222,
            receiverID: 0x3333_4444,
            magic: RSBA1Constants.tokenAckMagic,
            innerSeq: 0x0005,
            tokRequest: 0x1234,
            token: 0xDEAD_BEEF
        )
        #expect(req.count == 64)
        #expect(req.readU32BE(at: 0x10) == 0x30)
        #expect(req[0x14] == 0x01)
        #expect(req[0x15] == 0x02)
        #expect(req.readU16BE(at: 0x16) == 0x0005)
        #expect(req.readU16LE(at: 0x1A) == 0x1234)
        #expect(req.readU32LE(at: 0x1C) == 0xDEAD_BEEF)
        #expect(req.readU16BE(at: 0x24) == 0x0798)

        var resp = RSBA1OuterHeader(length: 64, type: 0, sequence: 2, senderID: 0x3333_4444, receiverID: 0x1111_2222)
            .encode(totalLength: 64)
        resp.writeU8(0x01, at: 0x14)
        resp.writeU8(RSBA1Constants.tokenRenewMagic, at: 0x15)
        resp.writeU16LE(0x1234, at: 0x1A)
        resp.writeU32LE(0xDEAD_BEEF, at: 0x1C)
        resp.writeU32LE(0xFFFF_FFFF, at: 0x30)

        let parsed = RSBA1Packet.TokenResponse.parse(resp)
        #expect(parsed?.requestReply == 0x01)
        #expect(parsed?.requestType == RSBA1Constants.tokenRenewMagic)
        #expect(parsed?.tokRequest == 0x1234)
        #expect(parsed?.token == 0xDEAD_BEEF)
        #expect(parsed?.isRejected == true)
    }

    // MARK: - Capabilities, Stream Request, ConnInfo, Stream Status

    @Test("parseCapabilities handles single and multi-radio packets with GUID and 0x8010 MAC")
    func capabilitiesParsing() {
        let total = 0x42 + 2 * 0x66
        var pkt = RSBA1OuterHeader(length: UInt32(total), type: 0, sequence: 3, senderID: 0x3333_4444, receiverID: 0x1111_2222)
            .encode(totalLength: total)
        pkt.writeU16BE(2, at: 0x40)

        // Radio 0: GUID-based IC-7300MK2
        let base0 = 0x42
        let guid0 = Data((0..<16).map { UInt8($0 + 1) })
        pkt.writeBytes(guid0, at: base0)
        pkt.writeBytes("IC-7300MK2".utf8, at: base0 + 0x10)
        pkt.writeBytes("Audio7300".utf8, at: base0 + 0x30)
        pkt.writeU8(0xB6, at: base0 + 0x52)
        pkt.writeU16LE(0x00FF, at: base0 + 0x53)
        pkt.writeU16LE(0x000F, at: base0 + 0x55)
        pkt.writeU32BE(115_200, at: base0 + 0x5A)

        // Radio 1: 0x8010 MAC-based IC-705
        let base1 = 0x42 + 0x66
        let mac1 = Data([0x00, 0x90, 0xC7, 0x11, 0x22, 0x33])
        pkt.writeU16LE(0x8010, at: base1 + 0x07)
        pkt.writeBytes(mac1, at: base1 + 0x0A)
        pkt.writeBytes("IC-705".utf8, at: base1 + 0x10)
        pkt.writeBytes("Audio705".utf8, at: base1 + 0x30)
        pkt.writeU8(0xA4, at: base1 + 0x52)
        pkt.writeU16LE(0x0003, at: base1 + 0x53)
        pkt.writeU16LE(0x0001, at: base1 + 0x55)
        pkt.writeU32BE(19_200, at: base1 + 0x5A)

        let radios = RSBA1Packet.parseCapabilities(pkt)
        #expect(radios?.count == 2)
        #expect(radios?[0].useGUID == true)
        #expect(radios?[0].guid == guid0)
        #expect(radios?[0].name == "IC-7300MK2")
        #expect(radios?[0].audioName == "Audio7300")
        #expect(radios?[0].civAddress == 0xB6)
        #expect(radios?[0].baudRate == 115_200)

        #expect(radios?[1].useGUID == false)
        #expect(radios?[1].commonCap == 0x8010)
        #expect(radios?[1].macAddress == mac1)
        #expect(radios?[1].name == "IC-705")
        #expect(radios?[1].civAddress == 0xA4)
        #expect(radios?[1].baudRate == 19_200)

        #expect(RSBA1Packet.parseCapabilities(pkt.prefix(167)) == nil)
    }

    @Test("streamRequest encodes GUID vs 0x8010 MAC modes properly")
    func streamRequestEncoding() throws {
        let user = try Passcode.encode("op")
        let guid = Data(repeating: 0xAA, count: 16)
        let mac = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC])

        let guidRadio = RSBA1Packet.DiscoveredRadio(
            guid: guid,
            commonCap: 0x0001,
            macAddress: Data(count: 6),
            name: "IC-7300MK2",
            audioName: "Audio",
            civAddress: 0xB6
        )
        let guidReq = RSBA1Packet.streamRequest(
            senderID: 1,
            receiverID: 2,
            innerSeq: 7,
            tokRequest: 0x5555,
            token: 0x6666_7777,
            radio: guidRadio,
            encodedUsername: user,
            civLocalPort: 50002,
            audioLocalPort: 50003,
            txBufferMs: 250
        )
        #expect(guidReq.count == 144)
        #expect(guidReq.readU32BE(at: 0x10) == 0x80)
        #expect(guidReq[0x14] == 0x01)
        #expect(guidReq[0x15] == 0x03)
        #expect(guidReq.subdata(in: 0x20..<0x30) == guid)
        #expect(guidReq.readNullTerminatedASCII(in: 0x40..<0x60) == "IC-7300MK2")
        #expect(guidReq.subdata(in: 0x60..<0x70) == user)
        #expect(Array(guidReq[0x70..<0x74]) == [1, 1, 4, 4])
        #expect(guidReq.readU32BE(at: 0x74) == 48_000)
        #expect(guidReq.readU32BE(at: 0x78) == 48_000)
        #expect(guidReq.readU32BE(at: 0x7C) == 50_002)
        #expect(guidReq.readU32BE(at: 0x80) == 50_003)
        #expect(guidReq.readU32BE(at: 0x84) == 250)
        #expect(guidReq[0x88] == 1)

        let macRadio = RSBA1Packet.DiscoveredRadio(
            guid: Data(count: 16),
            commonCap: 0x8010,
            macAddress: mac,
            name: "IC-705",
            audioName: "Audio",
            civAddress: 0xA4
        )
        let macReq = RSBA1Packet.streamRequest(
            senderID: 1,
            receiverID: 2,
            innerSeq: 8,
            tokRequest: 0x5555,
            token: 0x6666_7777,
            radio: macRadio,
            encodedUsername: user,
            civLocalPort: 50002,
            audioLocalPort: 50003
        )
        #expect(macReq.subdata(in: 0x20..<0x27) == Data(count: 7))
        #expect(macReq.readU16LE(at: 0x27) == 0x8010)
        #expect(macReq.subdata(in: 0x2A..<0x30) == mac)
        #expect(macReq.readU32BE(at: 0x84) == 300)
    }

    @Test("ConnInfoNotice and StreamStatusPacket (0x50) parse correctly")
    func connInfoAndStreamStatus() {
        var conn = RSBA1OuterHeader(length: 144, type: 0, sequence: 12, senderID: 10, receiverID: 20)
            .encode(totalLength: 144)
        conn.writeU8(0x02, at: 0x14)
        conn.writeU16LE(0x2222, at: 0x1A)
        conn.writeU32LE(0x9999_8888, at: 0x1C)
        conn.writeU16LE(0x8010, at: 0x27)
        conn.writeBytes([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF], at: 0x2A)
        conn.writeBytes("IC-7300MK2".utf8, at: 0x40)
        conn.writeU32LE(1, at: 0x60)
        conn.writeBytes("SHACK-PC".utf8, at: 0x64)

        let parsedConn = RSBA1Packet.ConnInfoNotice.parse(conn)
        #expect(parsedConn?.sequence == 12)
        #expect(parsedConn?.requestReply == 0x02)
        #expect(parsedConn?.commonCap == 0x8010)
        #expect(parsedConn?.radioName == "IC-7300MK2")
        #expect(parsedConn?.isBusy == true)
        #expect(parsedConn?.computerName == "SHACK-PC")

        var status = RSBA1OuterHeader(length: 80, type: 0, sequence: 13, senderID: 10, receiverID: 20)
            .encode(totalLength: 80)
        status.writeU32LE(0, at: 0x30)
        status.writeU8(0x00, at: 0x40)
        status.writeU16BE(50002, at: 0x42)
        status.writeU16BE(50003, at: 0x46)

        let parsedStatus = RSBA1Packet.StreamStatusPacket.parse(status)
        #expect(parsedStatus?.isRejected == false)
        #expect(parsedStatus?.isDisconnected == false)
        #expect(parsedStatus?.civPort == 50002)
        #expect(parsedStatus?.audioPort == 50003)

        status.writeU32LE(0xFFFF_FFFF, at: 0x30)
        status.writeU8(0x01, at: 0x40)
        let rejected = RSBA1Packet.StreamStatusPacket.parse(status)
        #expect(rejected?.isRejected == true)
        #expect(rejected?.isDisconnected == true)
    }

    // MARK: - CI-V & Audio

    @Test("civOpenClose and >255B spectrum civData round-trip")
    func civPackets() {
        let open = RSBA1Packet.civOpenClose(senderID: 1, receiverID: 2, sendSeq: 0x0102, isClose: false)
        #expect(open.count == 22)
        #expect(open[0x10] == 0xC0)
        #expect(open[0x11] == 0x01)
        #expect(open[0x12] == 0x00)
        #expect(open.readU16BE(at: 0x13) == 0x0102)
        #expect(open[0x15] == 0x04)

        let close = RSBA1Packet.civOpenClose(senderID: 1, receiverID: 2, sendSeq: 0x0103, isClose: true)
        #expect(close[0x15] == 0x00)

        let spectrumPayload = Data([0xFE, 0xFE, 0xE0, 0xB6, 0x27, 0x00]) + Data(repeating: 0x55, count: 310) + Data([0xFD])
        #expect(spectrumPayload.count > 255)
        let civPkt = RSBA1Packet.civData(senderID: 1, receiverID: 2, sendSeq: 0x0040, payload: spectrumPayload)
        #expect(civPkt.count == 21 + spectrumPayload.count)
        #expect(civPkt[0x10] == 0xC1)
        #expect(civPkt.readU16LE(at: 0x11) == UInt16(spectrumPayload.count))
        #expect(civPkt.readU16BE(at: 0x13) == 0x0040)
        #expect(RSBA1Packet.parseCIVData(civPkt) == spectrumPayload)

        // Slice-safe parsing
        let padded = Data([0xAA, 0xBB]) + civPkt
        #expect(RSBA1Packet.parseCIVData(padded.dropFirst(2)) == spectrumPayload)

        // Invalid marker returns nil
        var badMarker = civPkt
        badMarker[0x10] = 0xC0
        #expect(RSBA1Packet.parseCIVData(badMarker) == nil)
    }

    @Test("audioFrame, splitTxPCMFrame1920 (1364+556), and parseAudioPayload work cleanly")
    func audioPacketsAndSplit() throws {
        let pcm1920 = Data((0..<1920).map { UInt8($0 & 0xFF) })
        let split = try RSBA1Packet.splitTxPCMFrame1920(
            pcm1920,
            senderID: 0x1111_2222,
            receiverID: 0x3333_4444,
            startingAudioSeq: 0xFFFF
        )

        #expect(split.part1.count == 1388) // 0x056C
        #expect(split.part2.count == 580)  // 0x0244
        #expect(split.nextAudioSeq == 1)   // 0xFFFF &+ 2 == 1

        #expect(split.part1[0x10] == 0x80)
        #expect(split.part1[0x11] == 0x00)
        #expect(split.part1.readU16BE(at: 0x12) == 0xFFFF)
        #expect(split.part1.readU16BE(at: 0x14) == 0)
        #expect(split.part1.readU16BE(at: 0x16) == 1364)

        #expect(split.part2.readU16BE(at: 0x12) == 0x0000)
        #expect(split.part2.readU16BE(at: 0x16) == 556)

        let parsed1 = RSBA1Packet.parseAudioPayload(split.part1)
        let parsed2 = RSBA1Packet.parseAudioPayload(split.part2)
        #expect(parsed1?.count == 1364)
        #expect(parsed2?.count == 556)
        #expect((parsed1 ?? Data()) + (parsed2 ?? Data()) == pcm1920)

        // Odd PCM payload length rejected
        let oddAudio = RSBA1Packet.audioFrame(senderID: 1, receiverID: 2, sendAudioSeq: 1, pcmPayload: Data([1, 2, 3]))
        #expect(RSBA1Packet.parseAudioPayload(oddAudio) == nil)

        // Wrong TX PCM frame size throws invalidInput
        #expect(throws: RadioClientError.invalidInput("TX PCM frame must be exactly 1920 bytes")) {
            try RSBA1Packet.splitTxPCMFrame1920(Data(count: 1918), senderID: 1, receiverID: 2, startingAudioSeq: 0)
        }
    }
}
