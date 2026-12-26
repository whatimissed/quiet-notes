#!/bin/bash
set -e

if [ "$#" -lt 2 ]; then
  echo "用法: bash mix_episode.command <集数ID，如 ep02> <人声wav1> [人声wav2 ...]"
  echo "可选环境变量 BGM=/path/to/bgm.mp4 指定其他配乐"
  exit 1
fi

DIR="$(cd "$(dirname "$0")" && pwd)"
EP_ID="$1"
shift
BGM="${BGM:-$DIR/bgm/default_bgm.mp4}"
OUT="$DIR/episodes/${EP_ID}.m4a"
mkdir -p "$DIR/episodes"

echo "正在准备配乐与 ${#} 段人声..."
rm -f /tmp/bgm_export.m4a /tmp/bgm_44k.wav /tmp/mix_part_*.wav /tmp/ep_mixed.wav

if ! afconvert -f WAVE -d LEI16@44100 "$BGM" /tmp/bgm_44k.wav 2>/dev/null; then
  swift - "$BGM" << 'SWIFT'
import Foundation
import AVFoundation
let sem = DispatchSemaphore(value: 0)
let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { exit(1) }
exporter.outputURL = URL(fileURLWithPath: "/tmp/bgm_export.m4a")
exporter.outputFileType = .m4a
exporter.exportAsynchronously {
    if exporter.status != .completed { fputs("提取配乐失败: \(String(describing: exporter.error))\n", stderr); exit(1) }
    sem.signal()
}
sem.wait()
SWIFT
  afconvert -f WAVE -d LEI16@44100 /tmp/bgm_export.m4a /tmp/bgm_44k.wav
fi

PARTS=()
idx=1
for wav in "$@"; do
  tmp_wav="/tmp/mix_part_${idx}.wav"
  afconvert -f WAVE -d LEI16@44100 "$wav" "$tmp_wav"
  PARTS+=("$tmp_wav")
  idx=$((idx + 1))
done

echo "正在无缝拼接并混音..."
swift - "${PARTS[@]}" << 'SWIFT'
import Foundation
import AVFoundation

func readFloatSamples(url: URL, targetChannels: Int) throws -> [[Float]] {
    let file = try AVAudioFile(forReading: url)
    let frameCount = AVAudioFrameCount(file.length)
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: file.processingFormat.sampleRate, channels: file.processingFormat.channelCount, interleaved: false)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
    try file.read(into: buffer)
    let n = Int(buffer.frameLength)
    let ch = Int(format.channelCount)
    return (0..<targetChannels).map { c in
        let ptr = buffer.floatChannelData![min(c, ch - 1)]
        return Array(UnsafeBufferPointer(start: ptr, count: n))
    }
}

func rms(_ arr: [Float]) -> Float {
    var s: Double = 0
    let step = max(1, arr.count / 200000)
    var count = 0, i = 0
    while i < arr.count { let v = Double(arr[i]); s += v * v; count += 1; i += step }
    return Float(sqrt(s / Double(max(1, count))))
}

func main() throws {
    let partPaths = Array(CommandLine.arguments.dropFirst())
    let parts = try partPaths.map { try readFloatSamples(url: URL(fileURLWithPath: $0), targetChannels: 1)[0] }
    let bgm = try readFloatSamples(url: URL(fileURLWithPath: "/tmp/bgm_44k.wav"), targetChannels: 2)

    let sr = 44100
    let bgmFrames = bgm[0].count
    let introFrames = Int(3.0 * Double(sr))
    let gapFrames = Int(1.5 * Double(sr))
    let outroFrames = Int(5.0 * Double(sr))
    let partsTotal = parts.reduce(0) { $0 + $1.count } + max(0, parts.count - 1) * gapFrames
    let totalFrames = introFrames + partsTotal + outroFrames

    let vRMS = parts.map(rms).reduce(0, +) / Float(parts.count)
    let bRMS = (rms(bgm[0]) + rms(bgm[1])) / 2.0
    let targetRatio: Float = pow(10.0, -20.5 / 20.0)
    let bgmGain = min((vRMS * targetRatio) / max(1e-6, bRMS), 0.25)
    let voiceGain: Float = 0.92

    var voice = [Float](repeating: 0, count: totalFrames)
    var pos = introFrames
    for (pi, p) in parts.enumerated() {
        for i in 0..<p.count { voice[pos + i] = p[i] }
        pos += p.count + (pi < parts.count - 1 ? gapFrames : 0)
    }

    let xfadeFrames = min(Int(4.0 * Double(sr)), bgmFrames / 4)
    let usableBgmFrames = bgmFrames - xfadeFrames
    let fadeInFrames = Int(2.5 * Double(sr))
    let fadeOutFrames = Int(4.5 * Double(sr))

    let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sr), channels: 2, interleaved: false)!
    do {
        let outFile = try AVAudioFile(forWriting: URL(fileURLWithPath: "/tmp/ep_mixed.wav"), settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sr),
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        let chunkSize = 65536
        let chunkBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(chunkSize))!
        let bgmL = bgm[0], bgmR = bgm[1]
        var f = 0
        while f < totalFrames {
            let n = min(chunkSize, totalFrames - f)
            chunkBuf.frameLength = AVAudioFrameCount(n)
            let outL = chunkBuf.floatChannelData![0], outR = chunkBuf.floatChannelData![1]
            for i in 0..<n {
                let idx = f + i
                let loopIdx = idx / usableBgmFrames
                let offset = idx % usableBgmFrames
                var bl = bgmL[offset], br = bgmR[offset]
                if loopIdx > 0 && offset < xfadeFrames {
                    let tailPos = usableBgmFrames + offset
                    let t = Float(offset) / Float(xfadeFrames)
                    bl = bl * t + bgmL[tailPos] * (1.0 - t)
                    br = br * t + bgmR[tailPos] * (1.0 - t)
                }
                var env: Float = 1.0
                if idx < fadeInFrames { env = Float(idx) / Float(fadeInFrames) }
                else if idx > totalFrames - fadeOutFrames { env = max(0.0, Float(totalFrames - idx) / Float(fadeOutFrames)) }
                let v = voice[idx] * voiceGain
                let bgScale = bgmGain * env
                outL[i] = max(-0.98, min(0.98, v + bl * bgScale))
                outR[i] = max(-0.98, min(0.98, v + br * bgScale))
            }
            try outFile.write(from: chunkBuf)
            f += n
        }
    }
    print(String(format: "混音完成，总时长: %.1f 秒", Double(totalFrames) / Double(sr)))
}
try main()
SWIFT

afconvert -f m4af -d aac -b 192000 /tmp/ep_mixed.wav "$OUT"
rm -f /tmp/bgm_export.m4a /tmp/bgm_44k.wav /tmp/mix_part_*.wav /tmp/ep_mixed.wav
echo "✅ 已导出：$OUT"
afinfo "$OUT" | grep "estimated duration" || true
