// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// 16-byte RS-BA1 outer UDP header present on all control, retransmit, ping, CI-V, and audio packets.
public struct RSBA1OuterHeader: Equatable, Sendable {
    public var length: UInt32
    public var type: UInt16
    public var sequence: UInt16
    public var senderID: UInt32
    public var receiverID: UInt32

    public init(
        length: UInt32,
        type: UInt16,
        sequence: UInt16,
        senderID: UInt32,
        receiverID: UInt32
    ) {
        self.length = length
        self.type = type
        self.sequence = sequence
        self.senderID = senderID
        self.receiverID = receiverID
    }

    public static func parse(_ data: Data) -> RSBA1OuterHeader? {
        guard data.count >= RSBA1Constants.controlSize else { return nil }
        let length = data.readU32LE(at: 0)
        let type = data.readU16LE(at: 4)
        let sequence = data.readU16LE(at: 6)
        let senderID = data.readU32BE(at: 8)
        let receiverID = data.readU32BE(at: 12)

        let isExactLength = Int(length) == data.count
        // kappanhang pkt7.go radio ping quirk: some radios send length == 0 in 21-byte ping packets.
        let isRadioPingQuirk = data.count == RSBA1Constants.pingSize
            && type == RSBA1Constants.pktTypePing
            && length == 0
        guard isExactLength || isRadioPingQuirk else { return nil }

        return RSBA1OuterHeader(
            length: length,
            type: type,
            sequence: sequence,
            senderID: senderID,
            receiverID: receiverID
        )
    }

    public func encode(totalLength: Int? = nil) -> Data {
        let byteCount = max(RSBA1Constants.controlSize, totalLength ?? Int(length))
        var data = Data(count: byteCount)
        data.writeU32LE(UInt32(byteCount), at: 0)
        data.writeU16LE(type, at: 4)
        data.writeU16LE(sequence, at: 6)
        data.writeU32BE(senderID, at: 8)
        data.writeU32BE(receiverID, at: 12)
        return data
    }
}

/// Wire encoders and parsers for RS-BA1 UDP protocol packets.
public enum RSBA1Packet {
    public static func control(
        type: UInt16 = 0,
        sequence: UInt16 = 0,
        senderID: UInt32,
        receiverID: UInt32
    ) -> Data {
        RSBA1OuterHeader(
            length: UInt32(RSBA1Constants.controlSize),
            type: type,
            sequence: sequence,
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: RSBA1Constants.controlSize)
    }

    public static func retransmitSingle(
        sequence: UInt16,
        senderID: UInt32,
        receiverID: UInt32
    ) -> Data {
        control(
            type: RSBA1Constants.pktTypeRetransmit,
            sequence: sequence,
            senderID: senderID,
            receiverID: receiverID
        )
    }

    public static func retransmitMissing(
        _ sequences: [UInt16],
        senderID: UInt32,
        receiverID: UInt32
    ) -> Data {
        if sequences.isEmpty {
            return Data()
        }
        if sequences.count == 1 {
            return retransmitSingle(sequence: sequences[0], senderID: senderID, receiverID: receiverID)
        }

        let totalSize = RSBA1Constants.controlSize + 4 * sequences.count
        var data = RSBA1OuterHeader(
            length: UInt32(totalSize),
            type: RSBA1Constants.pktTypeRetransmit,
            sequence: 0,
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: totalSize)

        for (index, seq) in sequences.enumerated() {
            let offset = RSBA1Constants.controlSize + index * 4
            data.writeU16LE(seq, at: offset)
            data.writeU16LE(seq, at: offset + 2)
        }
        return data
    }

    public static func retransmitRange(
        first: UInt16,
        last: UInt16,
        senderID: UInt32,
        receiverID: UInt32
    ) -> Data {
        if first == last {
            return retransmitSingle(sequence: first, senderID: senderID, receiverID: receiverID)
        }

        var data = RSBA1OuterHeader(
            length: UInt32(RSBA1Constants.retransmitRangeSize),
            type: RSBA1Constants.pktTypeRetransmit,
            sequence: 0,
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: RSBA1Constants.retransmitRangeSize)
        data.writeU16LE(first, at: 16)
        data.writeU16LE(last, at: 18)
        return data
    }

    public static func parseRetransmitRequests(_ data: Data) -> [UInt16] {
        guard let header = RSBA1OuterHeader.parse(data),
              header.type == RSBA1Constants.pktTypeRetransmit else {
            return []
        }

        if data.count == RSBA1Constants.controlSize {
            return [data.readU16LE(at: 6)]
        }

        guard data.count >= RSBA1Constants.watchdogSize else { return [] }

        var result: [UInt16] = []
        var seen: Set<UInt16> = []
        var offset = RSBA1Constants.controlSize

        while offset + 4 <= data.count, result.count < 50 {
            let start = data.readU16LE(at: offset)
            let end = data.readU16LE(at: offset + 2)
            defer { offset += 4 }

            if offset > RSBA1Constants.controlSize && start == 0 && end == 0 {
                continue
            }

            var current = start
            while result.count < 50 {
                if seen.insert(current).inserted {
                    result.append(current)
                }
                if current == end {
                    break
                }
                current = current &+ 1
            }
        }

        return result
    }

    public struct PingPacket: Equatable, Sendable {
        public var sequence: UInt16
        public var senderID: UInt32
        public var receiverID: UInt32
        public var isReply: Bool
        public var timeOrToken: UInt32

        public init(
            sequence: UInt16,
            senderID: UInt32,
            receiverID: UInt32,
            isReply: Bool,
            timeOrToken: UInt32
        ) {
            self.sequence = sequence
            self.senderID = senderID
            self.receiverID = receiverID
            self.isReply = isReply
            self.timeOrToken = timeOrToken
        }

        public static func parse(_ data: Data) -> PingPacket? {
            guard data.count == RSBA1Constants.pingSize,
                  let header = RSBA1OuterHeader.parse(data),
                  header.type == RSBA1Constants.pktTypePing else {
                return nil
            }
            return PingPacket(
                sequence: header.sequence,
                senderID: header.senderID,
                receiverID: header.receiverID,
                isReply: data.readU8(at: 16) != 0,
                timeOrToken: data.readU32LE(at: 17)
            )
        }

        public func encode() -> Data {
            var data = RSBA1OuterHeader(
                length: UInt32(RSBA1Constants.pingSize),
                type: RSBA1Constants.pktTypePing,
                sequence: sequence,
                senderID: senderID,
                receiverID: receiverID
            ).encode(totalLength: RSBA1Constants.pingSize)
            data.writeU8(isReply ? 1 : 0, at: 16)
            data.writeU32LE(timeOrToken, at: 17)
            return data
        }
    }

    public static func login(
        senderID: UInt32,
        receiverID: UInt32,
        innerSeq: UInt16,
        tokRequest: UInt16,
        encodedUsername: Data,
        encodedPassword: Data,
        clientName: String
    ) -> Data {
        var data = RSBA1OuterHeader(
            length: UInt32(RSBA1Constants.loginSize),
            type: RSBA1Constants.pktTypeData,
            sequence: 0,
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: RSBA1Constants.loginSize)

        data.writeU32BE(0x70, at: 0x10)
        data.writeU8(0x01, at: 0x14)
        data.writeU8(0x00, at: 0x15)
        data.writeU16BE(innerSeq, at: 0x16)
        data.writeU16LE(tokRequest, at: 0x1A)
        data.writeBytes(encodedUsername.prefix(16), at: 0x40)
        data.writeBytes(encodedPassword.prefix(16), at: 0x50)
        data.writeBytes(clientName.utf8.prefix(15), at: 0x60)
        return data
    }

    public struct LoginResponse: Equatable, Sendable {
        public var senderID: UInt32
        public var receiverID: UInt32
        public var tokRequest: UInt16
        public var token: UInt32
        public var errorCode: UInt32
        public var connectionType: String

        public init(
            senderID: UInt32,
            receiverID: UInt32,
            tokRequest: UInt16,
            token: UInt32,
            errorCode: UInt32,
            connectionType: String
        ) {
            self.senderID = senderID
            self.receiverID = receiverID
            self.tokRequest = tokRequest
            self.token = token
            self.errorCode = errorCode
            self.connectionType = connectionType
        }

        public var isAuthFailure: Bool { errorCode == 0xFEFF_FFFF }

        public static func parse(_ data: Data) -> LoginResponse? {
            guard data.count == RSBA1Constants.loginResponseSize,
                  let header = RSBA1OuterHeader.parse(data),
                  header.type == RSBA1Constants.pktTypeData else {
                return nil
            }
            return LoginResponse(
                senderID: header.senderID,
                receiverID: header.receiverID,
                tokRequest: data.readU16LE(at: 0x1A),
                token: data.readU32LE(at: 0x1C),
                errorCode: data.readU32LE(at: 0x30),
                connectionType: data.readNullTerminatedASCII(in: 0x40..<0x50)
            )
        }
    }

    public static func tokenRequest(
        senderID: UInt32,
        receiverID: UInt32,
        magic: UInt8,
        innerSeq: UInt16,
        tokRequest: UInt16,
        token: UInt32
    ) -> Data {
        var data = RSBA1OuterHeader(
            length: UInt32(RSBA1Constants.tokenSize),
            type: RSBA1Constants.pktTypeData,
            sequence: 0,
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: RSBA1Constants.tokenSize)

        data.writeU32BE(0x30, at: 0x10)
        data.writeU8(0x01, at: 0x14)
        data.writeU8(magic, at: 0x15)
        data.writeU16BE(innerSeq, at: 0x16)
        data.writeU16LE(tokRequest, at: 0x1A)
        data.writeU32LE(token, at: 0x1C)
        data.writeU16BE(0x0798, at: 0x24)
        return data
    }

    public struct TokenResponse: Equatable, Sendable {
        public var senderID: UInt32
        public var receiverID: UInt32
        public var requestReply: UInt8
        public var requestType: UInt8
        public var tokRequest: UInt16
        public var token: UInt32
        public var responseCode: UInt32

        public init(
            senderID: UInt32,
            receiverID: UInt32,
            requestReply: UInt8,
            requestType: UInt8,
            tokRequest: UInt16,
            token: UInt32,
            responseCode: UInt32
        ) {
            self.senderID = senderID
            self.receiverID = receiverID
            self.requestReply = requestReply
            self.requestType = requestType
            self.tokRequest = tokRequest
            self.token = token
            self.responseCode = responseCode
        }

        public var isRejected: Bool { responseCode == 0xFFFF_FFFF }

        public static func parse(_ data: Data) -> TokenResponse? {
            guard data.count == RSBA1Constants.tokenSize,
                  let header = RSBA1OuterHeader.parse(data),
                  header.type == RSBA1Constants.pktTypeData else {
                return nil
            }
            return TokenResponse(
                senderID: header.senderID,
                receiverID: header.receiverID,
                requestReply: data.readU8(at: 0x14),
                requestType: data.readU8(at: 0x15),
                tokRequest: data.readU16LE(at: 0x1A),
                token: data.readU32LE(at: 0x1C),
                responseCode: data.readU32LE(at: 0x30)
            )
        }
    }

    public struct DiscoveredRadio: Equatable, Sendable {
        public var guid: Data
        public var commonCap: UInt16
        public var macAddress: Data
        public var name: String
        public var audioName: String
        public var civAddress: UInt8
        public var rxSampleRateFlags: UInt16
        public var txSampleRateFlags: UInt16
        public var baudRate: UInt32

        public init(
            guid: Data,
            commonCap: UInt16,
            macAddress: Data,
            name: String,
            audioName: String,
            civAddress: UInt8,
            rxSampleRateFlags: UInt16 = 0x00FF,
            txSampleRateFlags: UInt16 = 0x00FF,
            baudRate: UInt32 = 115_200
        ) {
            self.guid = guid
            self.commonCap = commonCap
            self.macAddress = macAddress
            self.name = name
            self.audioName = audioName
            self.civAddress = civAddress
            self.rxSampleRateFlags = rxSampleRateFlags
            self.txSampleRateFlags = txSampleRateFlags
            self.baudRate = baudRate
        }

        public var useGUID: Bool { commonCap != 0x8010 }
    }

    public static func parseCapabilities(_ data: Data) -> [DiscoveredRadio]? {
        let minSize = RSBA1Constants.capabilitiesHeaderSize + RSBA1Constants.radioCapSize
        guard data.count >= minSize,
              (data.count - RSBA1Constants.capabilitiesHeaderSize) % RSBA1Constants.radioCapSize == 0,
              let header = RSBA1OuterHeader.parse(data),
              header.type == RSBA1Constants.pktTypeData else {
            return nil
        }

        var radios: [DiscoveredRadio] = []
        for base in stride(from: RSBA1Constants.capabilitiesHeaderSize, to: data.count, by: RSBA1Constants.radioCapSize) {
            let guid = sliceCopy(data, offset: base, length: 16)
            let commonCap = data.readU16LE(at: base + 0x07)
            let macAddress = sliceCopy(data, offset: base + 0x0A, length: 6)
            let name = data.readNullTerminatedASCII(in: (base + 0x10)..<(base + 0x30))
            let audioName = data.readNullTerminatedASCII(in: (base + 0x30)..<(base + 0x50))
            let civAddress = data.readU8(at: base + 0x52)
            let rxSampleRateFlags = data.readU16LE(at: base + 0x53)
            let txSampleRateFlags = data.readU16LE(at: base + 0x55)
            let baudRate = data.readU32BE(at: base + 0x5A)

            radios.append(
                DiscoveredRadio(
                    guid: guid,
                    commonCap: commonCap,
                    macAddress: macAddress,
                    name: name,
                    audioName: audioName,
                    civAddress: civAddress,
                    rxSampleRateFlags: rxSampleRateFlags,
                    txSampleRateFlags: txSampleRateFlags,
                    baudRate: baudRate
                )
            )
        }
        return radios
    }

    public static func streamRequest(
        senderID: UInt32,
        receiverID: UInt32,
        innerSeq: UInt16,
        tokRequest: UInt16,
        token: UInt32,
        radio: DiscoveredRadio,
        encodedUsername: Data,
        civLocalPort: UInt16,
        audioLocalPort: UInt16,
        txBufferMs: UInt32 = 300
    ) -> Data {
        var data = RSBA1OuterHeader(
            length: UInt32(RSBA1Constants.connInfoSize),
            type: RSBA1Constants.pktTypeData,
            sequence: 0,
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: RSBA1Constants.connInfoSize)

        data.writeU32BE(0x80, at: 0x10)
        data.writeU8(0x01, at: 0x14)
        data.writeU8(RSBA1Constants.streamRequestMagic, at: 0x15)
        data.writeU16BE(innerSeq, at: 0x16)
        data.writeU16LE(tokRequest, at: 0x1A)
        data.writeU32LE(token, at: 0x1C)

        if radio.useGUID {
            data.writeBytes(radio.guid.prefix(16), at: 0x20)
        } else {
            data.writeU16LE(0x8010, at: 0x27)
            data.writeBytes(radio.macAddress.prefix(6), at: 0x2A)
        }

        data.writeBytes(radio.name.utf8.prefix(31), at: 0x40)
        data.writeBytes(encodedUsername.prefix(16), at: 0x60)
        data.writeBytes([1, 1, 4, 4], at: 0x70)
        data.writeU32BE(48_000, at: 0x74)
        data.writeU32BE(48_000, at: 0x78)
        data.writeU32BE(UInt32(civLocalPort), at: 0x7C)
        data.writeU32BE(UInt32(audioLocalPort), at: 0x80)
        data.writeU32BE(txBufferMs, at: 0x84)
        data.writeU8(1, at: 0x88)
        return data
    }

    public struct ConnInfoNotice: Equatable, Sendable {
        public var senderID: UInt32
        public var receiverID: UInt32
        public var sequence: UInt16
        public var requestReply: UInt8
        public var tokRequest: UInt16
        public var token: UInt32
        public var guid: Data
        public var commonCap: UInt16
        public var macAddress: Data
        public var radioName: String
        public var isBusy: Bool
        public var computerName: String

        public init(
            senderID: UInt32,
            receiverID: UInt32,
            sequence: UInt16,
            requestReply: UInt8,
            tokRequest: UInt16,
            token: UInt32,
            guid: Data,
            commonCap: UInt16,
            macAddress: Data,
            radioName: String,
            isBusy: Bool,
            computerName: String
        ) {
            self.senderID = senderID
            self.receiverID = receiverID
            self.sequence = sequence
            self.requestReply = requestReply
            self.tokRequest = tokRequest
            self.token = token
            self.guid = guid
            self.commonCap = commonCap
            self.macAddress = macAddress
            self.radioName = radioName
            self.isBusy = isBusy
            self.computerName = computerName
        }

        public static func parse(_ data: Data) -> ConnInfoNotice? {
            guard data.count == RSBA1Constants.connInfoSize,
                  let header = RSBA1OuterHeader.parse(data),
                  header.type == RSBA1Constants.pktTypeData else {
                return nil
            }
            return ConnInfoNotice(
                senderID: header.senderID,
                receiverID: header.receiverID,
                sequence: header.sequence,
                requestReply: data.readU8(at: 0x14),
                tokRequest: data.readU16LE(at: 0x1A),
                token: data.readU32LE(at: 0x1C),
                guid: sliceCopy(data, offset: 0x20, length: 16),
                commonCap: data.readU16LE(at: 0x27),
                macAddress: sliceCopy(data, offset: 0x2A, length: 6),
                radioName: data.readNullTerminatedASCII(in: 0x40..<0x60),
                isBusy: data.readU32LE(at: 0x60) != 0,
                computerName: data.readNullTerminatedASCII(in: 0x64..<0x74)
            )
        }
    }

    public struct StreamStatusPacket: Equatable, Sendable {
        public var senderID: UInt32
        public var receiverID: UInt32
        public var errorCode: UInt32
        public var isDisconnected: Bool
        public var civPort: UInt16
        public var audioPort: UInt16

        public init(
            senderID: UInt32,
            receiverID: UInt32,
            errorCode: UInt32,
            isDisconnected: Bool,
            civPort: UInt16,
            audioPort: UInt16
        ) {
            self.senderID = senderID
            self.receiverID = receiverID
            self.errorCode = errorCode
            self.isDisconnected = isDisconnected
            self.civPort = civPort
            self.audioPort = audioPort
        }

        public var isRejected: Bool { errorCode == 0xFFFF_FFFF }

        public static func parse(_ data: Data) -> StreamStatusPacket? {
            guard data.count == RSBA1Constants.statusSize,
                  let header = RSBA1OuterHeader.parse(data),
                  header.type == RSBA1Constants.pktTypeData else {
                return nil
            }
            return StreamStatusPacket(
                senderID: header.senderID,
                receiverID: header.receiverID,
                errorCode: data.readU32LE(at: 0x30),
                isDisconnected: data.readU8(at: 0x40) == 0x01,
                civPort: data.readU16BE(at: 0x42),
                audioPort: data.readU16BE(at: 0x46)
            )
        }
    }

    public static func civOpenClose(
        senderID: UInt32,
        receiverID: UInt32,
        sendSeq: UInt16,
        isClose: Bool,
        openMagic: UInt8 = 0x04
    ) -> Data {
        var data = RSBA1OuterHeader(
            length: UInt32(RSBA1Constants.openCloseSize),
            type: RSBA1Constants.pktTypeData,
            sequence: 0,
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: RSBA1Constants.openCloseSize)

        data.writeU8(0xC0, at: 0x10)
        data.writeU8(0x01, at: 0x11)
        data.writeU8(0x00, at: 0x12)
        data.writeU16BE(sendSeq, at: 0x13)
        data.writeU8(isClose ? 0x00 : openMagic, at: 0x15)
        return data
    }

    public static func civData(
        senderID: UInt32,
        receiverID: UInt32,
        sendSeq: UInt16,
        payload: Data
    ) -> Data {
        let totalSize = RSBA1Constants.civHeaderSize + payload.count
        var data = RSBA1OuterHeader(
            length: UInt32(totalSize),
            type: RSBA1Constants.pktTypeData,
            sequence: 0,
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: totalSize)

        data.writeU8(0xC1, at: 0x10)
        data.writeU16LE(UInt16(payload.count), at: 0x11)
        data.writeU16BE(sendSeq, at: 0x13)
        data.writeBytes(payload, at: 0x15)
        return data
    }

    public static func parseCIVData(_ data: Data) -> Data? {
        guard data.count >= RSBA1Constants.civHeaderSize + 1,
              let header = RSBA1OuterHeader.parse(data),
              header.type == RSBA1Constants.pktTypeData,
              data.readU8(at: 0x10) == 0xC1 else {
            return nil
        }

        let payloadLength = Int(data.readU16LE(at: 0x11))
        guard payloadLength == data.count - RSBA1Constants.civHeaderSize else {
            return nil
        }
        return sliceCopy(data, offset: RSBA1Constants.civHeaderSize, length: payloadLength)
    }

    public static func audioFrame(
        senderID: UInt32,
        receiverID: UInt32,
        sendAudioSeq: UInt16,
        pcmPayload: Data
    ) -> Data {
        let totalSize = RSBA1Constants.audioHeaderSize + pcmPayload.count
        var data = RSBA1OuterHeader(
            length: UInt32(totalSize),
            type: RSBA1Constants.pktTypeData,
            sequence: 0,
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: totalSize)

        data.writeU8(0x80, at: 0x10)
        data.writeU8(0x00, at: 0x11)
        data.writeU16BE(sendAudioSeq, at: 0x12)
        data.writeU16BE(0, at: 0x14)
        data.writeU16BE(UInt16(pcmPayload.count), at: 0x16)
        data.writeBytes(pcmPayload, at: 0x18)
        return data
    }

    public static func splitTxPCMFrame1920(
        _ pcm1920: Data,
        senderID: UInt32,
        receiverID: UInt32,
        startingAudioSeq: UInt16
    ) throws -> (part1: Data, part2: Data, nextAudioSeq: UInt16) {
        guard pcm1920.count == RSBA1Constants.txPCMFrameBytes else {
            throw RadioClientError.invalidInput("TX PCM frame must be exactly 1920 bytes")
        }

        let part1Payload = sliceCopy(pcm1920, offset: 0, length: RSBA1Constants.maxAudioPayloadBytes)
        let part2Payload = sliceCopy(
            pcm1920,
            offset: RSBA1Constants.maxAudioPayloadBytes,
            length: RSBA1Constants.txPCMFrameBytes - RSBA1Constants.maxAudioPayloadBytes
        )

        let part1 = audioFrame(
            senderID: senderID,
            receiverID: receiverID,
            sendAudioSeq: startingAudioSeq,
            pcmPayload: part1Payload
        )
        let part2 = audioFrame(
            senderID: senderID,
            receiverID: receiverID,
            sendAudioSeq: startingAudioSeq &+ 1,
            pcmPayload: part2Payload
        )
        return (part1: part1, part2: part2, nextAudioSeq: startingAudioSeq &+ 2)
    }

    public static func parseAudioPayload(_ data: Data) -> Data? {
        guard data.count > RSBA1Constants.audioHeaderSize,
              let header = RSBA1OuterHeader.parse(data),
              header.type == RSBA1Constants.pktTypeData else {
            return nil
        }

        let payloadLength = data.count - RSBA1Constants.audioHeaderSize
        guard Int(data.readU16BE(at: 0x16)) == payloadLength,
              payloadLength.isMultiple(of: 2) else {
            return nil
        }
        return sliceCopy(data, offset: RSBA1Constants.audioHeaderSize, length: payloadLength)
    }

    private static func sliceCopy(_ data: Data, offset: Int, length: Int) -> Data {
        let start = data.startIndex + offset
        return Data(data[start..<(start + length)])
    }
}
