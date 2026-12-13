import AVFoundation
import MediaToolbox

/// Lets the player go past 100%. AVPlayer.volume stops at 1.0, so anything above that
/// is applied by an audio tap that multiplies the samples, with a soft limiter so loud
/// parts get squashed instead of crackling.
enum VolumeBoost {
    /// Extra gain on top of the player's own volume (1 = none). Read on the audio thread.
    static var gain: Float = 1

    /// Puts the boost tap on an item. Safe to call on any item; does nothing if the
    /// item has no audio track or the tap can't be made.
    static func attach(to item: AVPlayerItem) {
        let asset = item.asset
        Task {
            guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                  let tap = makeTap() else { return }
            let params = AVMutableAudioMixInputParameters(track: track)
            params.audioTapProcessor = tap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            await MainActor.run { item.audioMix = mix }
        }
    }

    private static func makeTap() -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: Int32(kMTAudioProcessingTapCallbacksVersion_0),
            clientInfo: nil,
            init: { _, _, storageOut in
                // Per-tap flag: is the stream 32-bit float (the only format we touch)?
                let isFloat = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
                isFloat.initialize(to: false)
                storageOut.pointee = UnsafeMutableRawPointer(isFloat)
            },
            finalize: { tap in
                MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: Bool.self).deallocate()
            },
            prepare: { tap, _, format in
                let f = format.pointee
                let isFloat = f.mFormatID == kAudioFormatLinearPCM
                    && (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                    && f.mBitsPerChannel == 32
                MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: Bool.self).pointee = isFloat
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nil, framesOut) == noErr else { return }
                let g = VolumeBoost.gain
                guard g > 1.0001,
                      MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: Bool.self).pointee else { return }
                for buf in UnsafeMutableAudioBufferListPointer(buffers) {
                    guard let data = buf.mData else { continue }
                    let n = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                    let p = data.assumingMemoryBound(to: Float.self)
                    for i in 0..<n { p[i] = VolumeBoost.limit(p[i] * g) }
                }
            }
        )
        var tap: Unmanaged<MTAudioProcessingTap>?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            MTAudioProcessingTapCreationFlags(kMTAudioProcessingTapCreationFlag_PostEffects), &tap)
        guard status == noErr, let tap else { return nil }
        // Create rule: we own the +1, so take it.
        return tap.takeRetainedValue()
    }

    /// Clean below 0.8, then eases into ±1 instead of hard-clipping.
    @inline(__always)
    static func limit(_ x: Float) -> Float {
        let t: Float = 0.8
        let a = abs(x)
        guard a > t else { return x }
        let y = t + (1 - t) * tanh((a - t) / (1 - t))
        return x < 0 ? -y : y
    }
}
