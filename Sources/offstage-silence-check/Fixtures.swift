import Foundation

/// Fixture pages as `data:` URLs, so the checks need no server and touch no network.
enum Fixtures {
    /// A page with nothing focusable but one button: every key typed at it goes unhandled.
    static let plain = dataURL(html: """
        <!doctype html><title>silence plain</title>
        <style>body{margin:0}button{position:fixed;left:20px;top:20px;width:200px;height:60px}</style>
        <button id="go">go</button>
        """)

    /// A page with one text field and a log of the key and input events it sees (`window.__keys`), for the live case:
    /// the field is clicked through the NSEvent route, then unbound Meta chords are pressed into it.
    static let keyField = dataURL(html: """
        <!doctype html><title>silence live keys</title>
        <style>body{margin:0}input{position:fixed;left:20px;top:20px;width:200px;height:40px}</style>
        <input id="field" type="text" autocomplete="off">
        <script>
        window.__keys = [];
        for (const type of ['keydown', 'keyup', 'input']) {
          document.addEventListener(type, (event) => {
            window.__keys.push({type, key: event.key || null, meta: !!event.metaKey, trusted: event.isTrusted,
                                inputType: event.inputType || null});
          }, true);
        }
        </script>
        """)

    /// The center of the key field, in viewport points.
    static let keyFieldCenter = (x: 120.0, y: 40.0)

    /// A page whose button plays a looping WAV of all-zero samples through an audio element at
    /// volume 0.5. The samples are silence, so nothing is audible even when unmuted, but the
    /// output stream is real: Core Audio sees the process running output. `data-audio` on the
    /// body reports `running` once the element is playing, and `data-clicked` the click.
    /// (An AudioContext does not work here: WebKit interrupts a silent one in a page that is not
    /// visible, and an audio element does not load at all in a view with no window.)
    static let silentAudio = dataURL(html: """
        <!doctype html><title>silence audio</title>
        <style>body{margin:0}button{position:fixed;left:20px;top:20px;width:200px;height:60px}</style>
        <button id="go">go</button>
        <audio id="tone" loop src="data:audio/wav;base64,\(silentWave.base64EncodedString())"></audio>
        <script>
        tone.volume = 0.5;
        tone.onplaying = () => { document.body.dataset.audio = 'running'; };
        for (const type of ['play', 'playing', 'pause', 'suspend', 'emptied', 'error']) {
          tone.addEventListener(type, () => { document.body.dataset.element = type + ',paused=' + tone.paused; });
        }
        go.onclick = async () => {
          document.body.dataset.clicked = 'yes';
          try { await tone.play(); } catch (error) { document.body.dataset.error = String(error); }
        };
        </script>
        """)

    /// One second of 16-bit mono PCM at 8 kHz, every sample 0.
    private static var silentWave: Data {
        let sampleCount = 8000
        var wave = Data("RIFF".utf8)
        wave.append(littleEndian: UInt32(36 + sampleCount * 2))
        wave.append(contentsOf: Data("WAVEfmt ".utf8))
        wave.append(littleEndian: UInt32(16))
        wave.append(littleEndian: UInt16(1))
        wave.append(littleEndian: UInt16(1))
        wave.append(littleEndian: UInt32(8000))
        wave.append(littleEndian: UInt32(16000))
        wave.append(littleEndian: UInt16(2))
        wave.append(littleEndian: UInt16(16))
        wave.append(contentsOf: Data("data".utf8))
        wave.append(littleEndian: UInt32(sampleCount * 2))
        wave.append(Data(count: sampleCount * 2))
        return wave
    }

    /// The center of the fixtures' button, in viewport points.
    static let buttonCenter = (x: 120.0, y: 50.0)

    private static func dataURL(html: String) -> URL {
        URL(string: "data:text/html;base64," + Data(html.utf8).base64EncodedString())!
    }
}

private extension Data {
    mutating func append<Integer: FixedWidthInteger>(littleEndian value: Integer) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
