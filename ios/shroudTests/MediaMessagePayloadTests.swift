import Foundation
import Testing
@testable import shroud

/// Wire format shared with the web client (`parseMediaPayload`). Must survive JSON that
/// `JSONDecoder` on another iOS version rejects (missing zeros, doubles, extra keys).
struct MediaMessagePayloadTests {
    @Test
    func webStyleVoicePayloadParsesWithoutWidthHeight() throws {
        let json = #"{"t":"voice","mime":"audio/mp4","k":"a2V5","d":4200,"wf":"AQI="}"#
        let payload = try #require(MediaMessagePayload.parse(Data(json.utf8)))
        #expect(payload.isVoice)
        #expect(payload.w == 0)
        #expect(payload.h == 0)
        #expect(payload.d == 4200)
        #expect(payload.k == "a2V5")
        #expect(payload.wf == "AQI=")
    }

    /// A size no upload can have is dropped: blob-length maths on it would overflow and trap.
    @Test
    func aSizeNoUploadCanHaveIsDropped() throws {
        for size in ["9223372036854775807", "1099511627777", "0", "-5"] {
            let json = #"{"t":"file","mime":"application/pdf","k":"a2V5","n":"a.pdf","s":"# + size + "}"
            let payload = try #require(MediaMessagePayload.parse(Data(json.utf8)))
            #expect(payload.s == nil, "s = \(size)")
        }
        let json = #"{"t":"file","mime":"application/pdf","k":"a2V5","n":"a.pdf","s":1099511627776}"#
        #expect(try #require(MediaMessagePayload.parse(Data(json.utf8))).s == MediaMessagePayload.maxSize)
    }

    @Test
    func webStyleImagePayloadParses() throws {
        let json = #"{"t":"image","mime":"image/jpeg","w":800,"h":600,"k":"a2V5","s":12345,"th":"qqo="}"#
        let payload = try #require(MediaMessagePayload.parse(Data(json.utf8)))
        #expect(payload.isImage)
        #expect(payload.w == 800)
        #expect(payload.h == 600)
        #expect(payload.s == 12345)
        #expect(payload.previewJPEG?.count == 2)
    }

    @Test
    func numericFieldsAcceptJSONDoubles() throws {
        let json = #"{"t":"voice","mime":"audio/mp4","w":0.0,"h":0.0,"k":"a2V5","d":1500.0,"s":99.0}"#
        let payload = try #require(MediaMessagePayload.parse(Data(json.utf8)))
        #expect(payload.isVoice)
        #expect(payload.w == 0)
        #expect(payload.h == 0)
        #expect(payload.d == 1500)
        #expect(payload.s == 99)
    }

    @Test
    func extraKeysAndNullOptionalsAreIgnored() throws {
        let json = #"{"t":"video","mime":"video/mp4","w":1,"h":2,"k":"a2V5","c":null,"wf":null,"extra":true}"#
        let payload = try #require(MediaMessagePayload.parse(Data(json.utf8)))
        #expect(payload.isVideo)
        #expect(payload.c == nil)
        #expect(payload.wf == nil)
    }

    /// A caption, thumbnail or waveform that is not a string is dropped, and the rest of the
    /// payload still parses (the iOS half of November audit W1, fixed on the web in SHRO-16).
    @Test
    func nonStringCaptionThumbnailAndWaveformAreDropped() throws {
        let json = #"{"t":"voice","mime":"audio/mp4","k":"a2V5","d":4200,"c":42,"th":{"x":1},"wf":[1,2]}"#
        let voice = try #require(MediaMessagePayload.parse(Data(json.utf8)))
        #expect(voice.isVoice)
        #expect(voice.d == 4200)
        #expect(voice.c == nil)
        #expect(voice.th == nil)
        #expect(voice.wf == nil)

        let image = #"{"t":"image","mime":"image/jpeg","w":8,"h":6,"k":"a2V5","c":true,"th":7}"#
        let photo = try #require(MediaMessagePayload.parse(Data(image.utf8)))
        #expect(photo.isImage)
        #expect(photo.c == nil)
        #expect(photo.previewJPEG == nil)
    }

    @Test
    func mimeSniffsWhenTypeIsUnknown() throws {
        let json = #"{"t":"note","mime":"audio/mp4","k":"a2V5"}"#
        let payload = try #require(MediaMessagePayload.parse(Data(json.utf8)))
        #expect(payload.isVoice)
        #expect(!payload.isImage)
    }

    @Test
    func utf8BOMDoesNotHideAValidPayload() throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(contentsOf: #"{"t":"image","mime":"image/png","w":1,"h":1,"k":"a2V5"}"#.utf8)
        let payload = try #require(MediaMessagePayload.parse(data))
        #expect(payload.isImage)
    }

    @Test
    func encodedRoundTripsThroughParse() throws {
        let original = MediaMessagePayload(
            t: MediaMessagePayload.kindVoice,
            mime: "audio/mp4",
            w: 0,
            h: 0,
            k: "a2V5",
            c: "hello",
            d: 900,
            wf: "AQI=",
            th: nil,
            s: 44
        )
        let parsed = try #require(MediaMessagePayload.parse(try original.encoded()))
        #expect(parsed == original)
    }

    @Test
    func jsonEncoderOutputStillParses() throws {
        let original = MediaMessagePayload(
            t: MediaMessagePayload.kindImage,
            mime: "image/jpeg",
            w: 10,
            h: 20,
            k: "a2V5",
            c: nil,
            d: nil,
            wf: nil,
            th: "qqo=",
            s: 8
        )
        let encoded = try JSONEncoder().encode(original)
        let parsed = try #require(MediaMessagePayload.parse(encoded))
        #expect(parsed.t == original.t)
        #expect(parsed.w == 10)
        #expect(parsed.h == 20)
        #expect(parsed.th == "qqo=")
    }

    // MARK: - Voice takes (docs/voice-takes.md)

    private let takeID = "0b0e3a52-6a1f-4c0e-9b61-1f6d3c1a7e55"

    private func voice(_ extra: String) -> MediaMessagePayload? {
        MediaMessagePayload.parse(Data((#"{"t":"voice","mime":"audio/mp4","k":"a2V5","d":4200"# + extra + "}").utf8))
    }

    /// A note of a take of two or more carries the take's id, its place and the count.
    @Test
    func aNoteOfATakeReadsItsPlace() throws {
        let payload = try #require(voice(#","tk":"\#(takeID)","tp":2,"tn":3"#))
        #expect(payload.take == VoiceTakePlace(id: takeID, part: 2, count: 3))
        #expect(payload.isVoice)
        #expect(payload.d == 4200)
    }

    @Test
    func anOrdinaryNoteHasNoPlace() throws {
        #expect(try #require(voice("")).take == nil)
    }

    /// The fields are the sender's word: unless all three are well-formed, the note is an
    /// ordinary one, and the rest of the payload still parses.
    @Test
    func malformedTakeFieldsMakeAnOrdinaryNote() throws {
        let long = String(repeating: "a", count: 65)
        let malformed = [
            #","tp":1,"tn":2"#, // no id
            #","tk":"","tp":1,"tn":2"#,
            #","tk":"\#(long)","tp":1,"tn":2"#,
            #","tk":7,"tp":1,"tn":2"#,
            #","tk":"\#(takeID)","tn":2"#, // no place
            #","tk":"\#(takeID)","tp":1"#, // no count
            #","tk":"\#(takeID)","tp":0,"tn":2"#,
            #","tk":"\#(takeID)","tp":3,"tn":2"#,
            #","tk":"\#(takeID)","tp":1,"tn":1"#, // a take of one carries no fields
            #","tk":"\#(takeID)","tp":1,"tn":1001"#,
            #","tk":"\#(takeID)","tp":-1,"tn":2"#,
            #","tk":"\#(takeID)","tp":1.5,"tn":2"#,
            #","tk":"\#(takeID)","tp":"1","tn":"2""#,
            #","tk":"\#(takeID)","tp":true,"tn":2"#,
            #","tk":"\#(takeID)","tp":null,"tn":2"#,
        ]
        for fields in malformed {
            let payload = try #require(voice(fields), "\(fields)")
            #expect(payload.take == nil, "\(fields)")
            #expect(payload.isVoice)
        }
    }

    @Test
    func theLimitsOfAWellFormedPlaceAreKept() throws {
        let id = String(repeating: "a", count: 64)
        #expect(try #require(voice(#","tk":"\#(id)","tp":1000,"tn":1000"#)).take == VoiceTakePlace(id: id, part: 1000, count: 1000))
        #expect(try #require(voice(#","tk":"x","tp":1,"tn":2"#)).take == VoiceTakePlace(id: "x", part: 1, count: 2))
        // The id is compared as it is sent, not trimmed.
        #expect(try #require(voice(#","tk":" x ","tp":1,"tn":2"#)).take == VoiceTakePlace(id: " x ", part: 1, count: 2))
        // JSON has one number type: 2.0 is the integer 2.
        #expect(try #require(voice(#","tk":"x","tp":2.0,"tn":2.0"#)).take == VoiceTakePlace(id: "x", part: 2, count: 2))
    }

    @Test
    func aTakeNoteEncodesTheThreeFieldsAndRoundTrips() throws {
        var original = MediaMessagePayload(
            t: MediaMessagePayload.kindVoice, mime: "audio/mp4", w: 0, h: 0, k: "a2V5", d: 900, wf: "AQI="
        )
        original.take = VoiceTakePlace(id: takeID, part: 1, count: 2)
        let encoded = try original.encoded()
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["tk"] as? String == takeID)
        #expect(object["tp"] as? Int == 1)
        #expect(object["tn"] as? Int == 2)
        #expect(try #require(MediaMessagePayload.parse(encoded)) == original)
    }

    /// A take of one note carries none of the fields, so ordinary voice notes are unchanged.
    @Test
    func anOrdinaryNoteEncodesNoTakeFields() throws {
        let ordinary = MediaMessagePayload(
            t: MediaMessagePayload.kindVoice, mime: "audio/mp4", w: 0, h: 0, k: "a2V5", d: 900
        )
        let object = try #require(try JSONSerialization.jsonObject(with: try ordinary.encoded()) as? [String: Any])
        #expect(object["tk"] == nil)
        #expect(object["tp"] == nil)
        #expect(object["tn"] == nil)
    }

    // MARK: - Sending a take

    @Test
    func aTakeOfOneNoteHasNoPlaces() {
        #expect(VoiceTakePlace.places(forNotes: 1) == [nil])
        #expect(VoiceTakePlace.places(forNotes: 0).isEmpty)
    }

    /// Every note of a longer take carries the same lower-case UUID, its place from 1 and the count.
    @Test
    func aLongerTakeNumbersItsNotesUnderOneLowerCaseUUID() throws {
        let places = VoiceTakePlace.places(forNotes: 3)
        #expect(places.count == 3)
        let first = try #require(places.first.flatMap { $0 })
        #expect(first.id == first.id.lowercased())
        #expect(UUID(uuidString: first.id) != nil)
        #expect(places == [
            VoiceTakePlace(id: first.id, part: 1, count: 3),
            VoiceTakePlace(id: first.id, part: 2, count: 3),
            VoiceTakePlace(id: first.id, part: 3, count: 3),
        ])
        // Two takes never share an id.
        #expect(VoiceTakePlace.places(forNotes: 2).first.flatMap { $0 }?.id != first.id)
    }

    /// What is sealed for one note: the reply rides on the note it is given to, the place on all.
    @Test @MainActor
    func aVoiceNotePayloadCarriesItsPlaceAndRecipient() throws {
        let peer = UUID()
        let place = try #require(VoiceTakePlace(id: takeID, part: 2, count: 3))
        let payload = MediaMessagePayload.voiceNote(
            key: Data("key".utf8), durationMs: 1_200_000, waveform: [1, 2], transcript: nil,
            replyTo: nil, take: place, to: peer
        )
        let parsed = try #require(MediaMessagePayload.parse(try payload.encoded()))
        #expect(parsed.isVoice)
        #expect(parsed.mime == "audio/mp4")
        #expect(parsed.d == 1_200_000)
        #expect(parsed.take == place)
        #expect(parsed.re == nil)
        #expect(payload.to == peer)
    }
}
