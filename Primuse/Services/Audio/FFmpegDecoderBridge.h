#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FFmpegAudioFileInfo : NSObject
@property(nonatomic) NSTimeInterval duration;
@property(nonatomic) double sampleRate;
@property(nonatomic) NSInteger channelCount;
@property(nonatomic) NSInteger bitDepth;
@property(nonatomic) NSInteger bitRateKbps;
@property(nonatomic, copy) NSString *codecName;
@property(nonatomic, copy, nullable) NSString *spatialLayout;
@property(nonatomic, copy, nullable) NSString *outputLayout;
@property(nonatomic, copy) NSString *formatName;
@property(nonatomic) BOOL lossless;
@property(nonatomic) BOOL DSD;
/// Container tags, then the audio stream's, as [key, value] pairs in the
/// demuxer's own spelling. Filled only by +probeMetadataForURL:error:.
@property(nonatomic, copy) NSArray<NSArray<NSString *> *> *tags;
/// Attached picture (MP4 `covr`, Matroska image attachment), preferring
/// one named or described as the front cover. Metadata probe only.
@property(nonatomic, copy, nullable) NSData *coverArtData;
@end

@interface FFmpegAudioReadResult : NSObject
@property(nonatomic, nullable) AVAudioPCMBuffer *buffer;
@property(nonatomic) NSTimeInterval presentationTime;
@property(nonatomic) BOOL hasPresentationTime;
@end

/// Sequential input callback for non-seekable live HTTP radio streams.
typedef NSData * _Nullable (^FFmpegStreamReadBlock)(
    NSInteger maximumLength,
    BOOL *atEOF,
    NSError **error
);

/// Objective-C ownership layer over FFmpeg. The bridge exposes only Foundation
/// and AVFoundation values to Swift, keeping all AVFormat/AVCodec/Swr lifetime
/// rules and pointer arithmetic on one serial decoder task.
@interface FFmpegDecoderBridge : NSObject
/// Verifies MPEG frames in a bounded prefix, skipping any leading ID3v2 tag.
+ (BOOL)hasMPEGAudioFramesWithReader:(NSData * _Nullable (NS_NOESCAPE ^)(NSInteger offset, NSInteger length))reader
    NS_SWIFT_NAME(hasMPEGAudioFrames(read:));
+ (BOOL)dataContainsDTSSync:(NSData *)data;
+ (nullable NSNumber *)DTSSyncResultForURL:(NSURL *)url error:(NSError **)error;
+ (nullable NSNumber *)decodeSupportForURL:(NSURL *)url error:(NSError **)error;
+ (nullable FFmpegAudioFileInfo *)probeURL:(NSURL *)url error:(NSError **)error;
/// `probeURL` plus `tags` and `coverArtData`, for library metadata reads.
+ (nullable FFmpegAudioFileInfo *)probeMetadataForURL:(NSURL *)url error:(NSError **)error;
- (nullable instancetype)initWithURL:(NSURL *)url error:(NSError **)error;
/// Opt in to surround PCM up to the file player's processing limit.
/// Other initializers retain the stereo mix for multichannel sources.
- (nullable instancetype)initWithURL:(NSURL *)url
               maximumOutputChannels:(NSInteger)maximumOutputChannels
                               error:(NSError **)error;
/// Opens a decoder with a bounded FFmpeg I/O operation timeout. The default
/// initializer uses the playback-safe timeout chosen by the bridge.
- (nullable instancetype)initWithURL:(NSURL *)url
                           ioTimeout:(NSTimeInterval)ioTimeout
                               error:(NSError **)error;
/// Configure after open and before pulling the first buffer. Other codecs ignore this.
- (void)configureAV3AHeadphones:(BOOL)headphones maximumChannels:(NSInteger)maximumChannels
    NS_SWIFT_NAME(configureAV3A(headphones:maximumChannels:));
/// Opens a non-seekable live stream fed by `readBlock` (e.g. HTTP radio MP3/AAC/Ogg/Opus)
/// so live radio can reuse AudioEngine DSP (voice enhancement, EQ, compressor).
- (nullable instancetype)initWithStreamReadBlock:(FFmpegStreamReadBlock)readBlock
                                      formatHint:(nullable NSString *)formatHint
                                       ioTimeout:(NSTimeInterval)ioTimeout
                                           error:(NSError **)error;
- (nullable FFmpegAudioReadResult *)readNextBufferWithError:(NSError **)error;
- (BOOL)seekToTime:(NSTimeInterval)time error:(NSError **)error;
/// Interrupts an in-flight open/read/seek operation. Safe to call from a
/// different thread when the Swift stream is cancelled.
- (void)cancel;
@property(nonatomic, readonly) FFmpegAudioFileInfo *fileInfo;
@end

/// One offline mix of explicitly selected audio streams. Cancellation is safe from another thread.
@interface FFmpegKaraokeRenderJob : NSObject
- (BOOL)renderSource:(NSURL *)source
       audioOrdinals:(NSArray<NSNumber *> *)ordinals
                  to:(NSURL *)destination
               error:(NSError **)error NS_SWIFT_NAME(render(source:audioOrdinals:to:));
- (void)cancel;
@end

NS_ASSUME_NONNULL_END
