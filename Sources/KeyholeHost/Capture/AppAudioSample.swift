import AudioToolbox
import CoreMedia
import Foundation
import KeyholeCore

enum AppAudioSample {
    /// SCK supplies native Float32 PCM. Reject other layouts rather than interpreting their bytes.
    static func pcm(_ sample: CMSampleBuffer) -> Data? {
        guard sample.isValid, CMSampleBufferDataIsReady(sample),
              let description = CMSampleBufferGetFormatDescription(sample),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              format.mChannelsPerFrame == 1, format.mBitsPerChannel == 32, format.mBytesPerFrame == 4,
              format.mSampleRate == Double(AppAudioPacket.sampleRate) else { return nil }
        let count = CMSampleBufferGetNumSamples(sample)
        guard (1...AppAudioPacket.maxFrames).contains(count) else { return nil }
        var list = AudioBufferList()
        var storage: CMBlockBuffer?
        let result = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample,
            bufferListSizeNeededOut: nil, bufferListOut: &list, bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment), blockBufferOut: &storage)
        guard result == noErr, let storage, list.mNumberBuffers == 1, list.mBuffers.mNumberChannels == 1,
              Int(list.mBuffers.mDataByteSize) == count * 4, let bytes = list.mBuffers.mData else { return nil }
        return withExtendedLifetime(storage) {
            AppAudioPacket.pcm(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: Float.self), count: count))
        }
    }
}
