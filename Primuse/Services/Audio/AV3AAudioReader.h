#import "FFmpegDecoderBridge.h"
#include <libavformat/avformat.h>

// The demuxer and its interrupt callback are owned by FFmpegDecoderBridge.
// A raw AATF stream instead owns a seekable AVIOContext.
@interface AV3AAudioReader : NSObject
@property(nonatomic, readonly) FFmpegAudioFileInfo *fileInfo;
@property(nonatomic) BOOL headphones;
@property(nonatomic) NSInteger maximumChannels;
- (instancetype)initWithRawURL:(NSURL *)url interrupt:(AVIOInterruptCB)interrupt;
- (instancetype)initWithContainer:(AVFormatContext *)context stream:(int)index;
- (void)prepareOutput;
- (FFmpegAudioReadResult *)read:(NSError **)error;
- (BOOL)seek:(NSTimeInterval)time error:(NSError **)error;
@end
