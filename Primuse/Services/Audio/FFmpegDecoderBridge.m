#import "FFmpegDecoderBridge.h"
#import "AV3AAudioReader.h"
#import <AudioToolbox/AudioToolbox.h>

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avstring.h>
#include <libavutil/channel_layout.h>
#include <libavutil/error.h>
#include <libavutil/mathematics.h>
#include <libavutil/mem.h>
#include <libavutil/samplefmt.h>
#include <libswresample/swresample.h>
#include <stdatomic.h>
#include <stdint.h>
#include <limits.h>
#include <math.h>
#include <string.h>
#include <strings.h>
#include <time.h>

static NSString *const FFmpegDecoderErrorDomain = @"com.welape.yuanyin.ffmpeg-decoder";
static const NSTimeInterval FFmpegDefaultIOTimeout = 15.0;

typedef struct {
    atomic_bool cancelled;
    atomic_bool timedOut;
    atomic_uint_fast64_t deadlineNanos;
} FFmpegInterruptState;

static uint64_t FFmpegMonotonicNanos(void) {
    struct timespec now = {0};
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return 0;
    return (uint64_t)now.tv_sec * 1000000000ULL + (uint64_t)now.tv_nsec;
}

static void FFmpegBeginInterruptibleOperation(FFmpegInterruptState *state,
                                               uint64_t timeoutNanos) {
    atomic_store_explicit(&state->timedOut, false, memory_order_release);
    if (atomic_load_explicit(&state->cancelled, memory_order_acquire)) {
        atomic_store_explicit(&state->deadlineNanos, 0, memory_order_release);
        return;
    }
    uint64_t now = FFmpegMonotonicNanos();
    uint64_t deadline = now > UINT64_MAX - timeoutNanos
        ? UINT64_MAX : now + timeoutNanos;
    atomic_store_explicit(&state->deadlineNanos, deadline, memory_order_release);
}

static int FFmpegInterruptCallback(void *opaque) {
    FFmpegInterruptState *state = opaque;
    if (!state) return 0;
    if (atomic_load_explicit(&state->cancelled, memory_order_acquire)) return 1;
    uint64_t deadline = atomic_load_explicit(&state->deadlineNanos, memory_order_acquire);
    uint64_t now = FFmpegMonotonicNanos();
    if (deadline > 0 && now >= deadline) {
        atomic_store_explicit(&state->timedOut, true, memory_order_release);
        return 1;
    }
    return 0;
}

static NSString *FFmpegErrorMessage(int code) {
    char buffer[AV_ERROR_MAX_STRING_SIZE] = {0};
    if (av_strerror(code, buffer, sizeof(buffer)) < 0) return @"Unknown FFmpeg error";
    NSString *message = [NSString stringWithUTF8String:buffer];
    return message ?: @"Unknown FFmpeg error";
}

static NSError *FFmpegError(int code, NSString *operation) {
    return [NSError errorWithDomain:FFmpegDecoderErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey:
                               [NSString stringWithFormat:@"%@: %@", operation, FFmpegErrorMessage(code)]}];
}

static NSError *FFmpegOperationError(int code,
                                     NSString *operation,
                                     FFmpegInterruptState *state) {
    if (state && atomic_load_explicit(&state->timedOut, memory_order_acquire)) {
        return [NSError errorWithDomain:NSURLErrorDomain
                                   code:NSURLErrorTimedOut
                               userInfo:@{NSLocalizedDescriptionKey:
                                   [NSString stringWithFormat:@"%@ timed out", operation]}];
    }
    return FFmpegError(code, operation);
}

// Normalize alternate layouts (e.g. DTS 5.1 side vs. back) before labelling
// the PCM planes. Stereo-only callers keep libswresample's normalized mix,
// including centre/dialogue that can be lost by a simple channel map.
static AVChannelLayout FFmpegSurroundOutputLayout(const AVChannelLayout *input, NSInteger limit) {
    if (limit <= 2) return (AVChannelLayout)AV_CHANNEL_LAYOUT_STEREO;
    if (limit >= 8 && input->nb_channels >= 8) return (AVChannelLayout)AV_CHANNEL_LAYOUT_7POINT1;
    if (limit >= 7 && input->nb_channels == 7) return (AVChannelLayout)AV_CHANNEL_LAYOUT_6POINT1;
    if (limit >= 6 && input->nb_channels >= 6) return (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT1;
    if (input->order == AV_CHANNEL_ORDER_NATIVE && input->nb_channels <= limit) {
        switch (input->u.mask) {
            case AV_CH_LAYOUT_2POINT1:
            case AV_CH_LAYOUT_2_1:
            case AV_CH_LAYOUT_3POINT1:
            case AV_CH_LAYOUT_4POINT0:
            case AV_CH_LAYOUT_4POINT1:
                return (AVChannelLayout)AV_CHANNEL_LAYOUT_MASK(input->nb_channels, input->u.mask);
        }
    }
    if (limit >= 5 && input->nb_channels == 5) return (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT0;
    if (limit >= 4 && input->nb_channels == 4) return (AVChannelLayout)AV_CHANNEL_LAYOUT_QUAD;
    if (limit >= 3 && input->nb_channels == 3) return (AVChannelLayout)AV_CHANNEL_LAYOUT_SURROUND;
    return (AVChannelLayout)AV_CHANNEL_LAYOUT_STEREO;
}

static AVAudioChannelLayout *FFmpegAudioChannelLayout(const AVChannelLayout *layout) {
    const int channels = layout->nb_channels;
    AudioChannelLayoutTag tag;
    if (channels == 1) tag = kAudioChannelLayoutTag_Mono;
    else if (channels == 2) tag = kAudioChannelLayoutTag_Stereo;
    else switch (layout->u.mask) {
        case AV_CH_LAYOUT_2POINT1: tag = kAudioChannelLayoutTag_WAVE_2_1; break;
        case AV_CH_LAYOUT_2_1: tag = kAudioChannelLayoutTag_ITU_2_1; break;
        case AV_CH_LAYOUT_SURROUND: tag = kAudioChannelLayoutTag_MPEG_3_0_A; break;
        case AV_CH_LAYOUT_3POINT1: tag = kAudioChannelLayoutTag_DVD_10; break;
        case AV_CH_LAYOUT_4POINT0: tag = kAudioChannelLayoutTag_MPEG_4_0_A; break;
        case AV_CH_LAYOUT_QUAD: tag = kAudioChannelLayoutTag_Quadraphonic; break;
        case AV_CH_LAYOUT_4POINT1: tag = kAudioChannelLayoutTag_DVD_11; break;
        case AV_CH_LAYOUT_5POINT0: tag = kAudioChannelLayoutTag_MPEG_5_0_A; break;
        case AV_CH_LAYOUT_5POINT1: tag = kAudioChannelLayoutTag_MPEG_5_1_A; break;
        // FFmpeg orders the back channels before the side channels.
        case AV_CH_LAYOUT_6POINT1: tag = kAudioChannelLayoutTag_WAVE_6_1; break;
        case AV_CH_LAYOUT_7POINT1: tag = kAudioChannelLayoutTag_WAVE_7_1; break;
        default:
            if (channels <= 0 || channels > UINT16_MAX) return nil;
            tag = kAudioChannelLayoutTag_DiscreteInOrder | (AudioChannelLayoutTag)channels;
            break;
    }
    return [[AVAudioChannelLayout alloc] initWithLayoutTag:tag];
}

static BOOL FFmpegCodecIsDSD(enum AVCodecID codecID) {
    switch (codecID) {
        case AV_CODEC_ID_DSD_LSBF:
        case AV_CODEC_ID_DSD_MSBF:
        case AV_CODEC_ID_DSD_LSBF_PLANAR:
        case AV_CODEC_ID_DSD_MSBF_PLANAR:
        case AV_CODEC_ID_DST:
            return YES;
        default:
            return NO;
    }
}

/// Raw elementary streams such as MLP/TrueHD often omit both stream and
/// container duration. Their demuxers still expose packet timestamps and
/// durations, so scan packet headers (without decoding PCM) as an authoritative
/// fallback. A separate format context keeps the real decoder positioned at
/// the beginning of the file.
static NSTimeInterval FFmpegPacketDuration(NSURL *url,
                                           const AVInputFormat *forcedInputFormat,
                                           FFmpegInterruptState *interruptState,
                                           uint64_t timeoutNanos,
                                           int *readError) {
    if (readError) *readError = 0;
    AVFormatContext *context = avformat_alloc_context();
    if (!context) {
        if (readError) *readError = AVERROR(ENOMEM);
        return 0;
    }
    context->interrupt_callback.callback = FFmpegInterruptCallback;
    context->interrupt_callback.opaque = interruptState;
    FFmpegBeginInterruptibleOperation(interruptState, timeoutNanos);
    int result = avformat_open_input(&context, url.fileSystemRepresentation,
                                     forcedInputFormat, NULL);
    if (result < 0) {
        if (readError) *readError = result;
        avformat_close_input(&context);
        return 0;
    }
    FFmpegBeginInterruptibleOperation(interruptState, timeoutNanos);
    result = avformat_find_stream_info(context, NULL);
    if (result < 0) {
        if (readError) *readError = result;
        avformat_close_input(&context);
        return 0;
    }

    int streamIndex = av_find_best_stream(context, AVMEDIA_TYPE_AUDIO,
                                          -1, -1, NULL, 0);
    if (streamIndex < 0) {
        if (readError) *readError = streamIndex;
        avformat_close_input(&context);
        return 0;
    }

    AVStream *stream = context->streams[streamIndex];
    AVRational timeBase = stream->time_base;
    AVPacket *packet = av_packet_alloc();
    if (!packet) {
        if (readError) *readError = AVERROR(ENOMEM);
        avformat_close_input(&context);
        return 0;
    }

    int64_t earliestTimestamp = INT64_MAX;
    int64_t latestEndTimestamp = INT64_MIN;
    int64_t accumulatedDuration = 0;
    // This is a metadata probe, not realtime playback. Give the complete scan
    // one total budget so a long stream cannot extend its deadline forever by
    // yielding one packet just before every timeout.
    FFmpegBeginInterruptibleOperation(interruptState, timeoutNanos);
    while ((result = av_read_frame(context, packet)) >= 0) {
        if (packet->stream_index == streamIndex) {
            int64_t timestamp = packet->pts != AV_NOPTS_VALUE
                ? packet->pts : packet->dts;
            if (timestamp != AV_NOPTS_VALUE) {
                earliestTimestamp = MIN(earliestTimestamp, timestamp);
                int64_t endTimestamp = timestamp;
                if (packet->duration > 0 &&
                    timestamp <= INT64_MAX - packet->duration) {
                    endTimestamp += packet->duration;
                }
                latestEndTimestamp = MAX(latestEndTimestamp, endTimestamp);
            }
            if (packet->duration > 0 &&
                accumulatedDuration <= INT64_MAX - packet->duration) {
                accumulatedDuration += packet->duration;
            }
        }
        av_packet_unref(packet);
    }

    av_packet_free(&packet);
    avformat_close_input(&context);

    BOOL interrupted = atomic_load_explicit(&interruptState->timedOut, memory_order_acquire)
        || atomic_load_explicit(&interruptState->cancelled, memory_order_acquire);
    if (interrupted || (result < 0 && result != AVERROR_EOF)) {
        if (readError) *readError = result < 0 ? result : AVERROR_EXIT;
        return 0;
    }

    int64_t durationTicks = 0;
    if (earliestTimestamp != INT64_MAX && latestEndTimestamp != INT64_MIN &&
        latestEndTimestamp > earliestTimestamp) {
        durationTicks = latestEndTimestamp - earliestTimestamp;
    } else if (accumulatedDuration > 0) {
        durationTicks = accumulatedDuration;
    }
    NSTimeInterval duration = durationTicks * av_q2d(timeBase);
    return isfinite(duration) && duration > 0 ? duration : 0;
}

@implementation FFmpegAudioFileInfo
- (instancetype)init {
    self = [super init];
    if (self) _tags = @[];
    return self;
}
@end

/// Largest attached picture copied out of a container. Anything bigger is
/// not a cover a list row or the lock screen needs.
static const int FFmpegMaximumAttachedPictureBytes = 16 * 1024 * 1024;

static void FFmpegAppendTags(const AVDictionary *dictionary,
                             NSMutableArray<NSArray<NSString *> *> *tags) {
    const AVDictionaryEntry *entry = NULL;
    while ((entry = av_dict_iterate(dictionary, entry))) {
        if (!entry->key || !entry->value) continue;
        // Invalid UTF-8 yields nil, which the length checks also reject.
        NSString *key = [NSString stringWithUTF8String:entry->key];
        NSString *value = [NSString stringWithUTF8String:entry->value];
        if (key.length == 0 || value.length == 0) continue;
        [tags addObject:@[key, value]];
    }
}

static NSData *FFmpegAttachedPicture(const AVFormatContext *context) {
    NSData *fallback = nil;
    for (unsigned int index = 0; index < context->nb_streams; index++) {
        const AVStream *stream = context->streams[index];
        if (!(stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) continue;
        const AVPacket *picture = &stream->attached_pic;
        if (!picture->data || picture->size <= 0 ||
            picture->size > FFmpegMaximumAttachedPictureBytes) continue;
        NSData *data = [NSData dataWithBytes:picture->data
                                      length:(NSUInteger)picture->size];
        const AVDictionaryEntry *name = av_dict_get(stream->metadata, "filename", NULL, 0);
        const AVDictionaryEntry *comment = av_dict_get(stream->metadata, "comment", NULL, 0);
        if ((name && strncasecmp(name->value, "cover", 5) == 0) ||
            (comment && strcasecmp(comment->value, "Cover (front)") == 0)) {
            return data;
        }
        if (!fallback) fallback = data;
    }
    return fallback;
}

@implementation FFmpegAudioReadResult
@end

@interface FFmpegDecoderBridge ()
+ (BOOL)URLContainsDTSSync:(NSURL *)url
            interruptState:(FFmpegInterruptState *)interruptState
               timeoutNanos:(uint64_t)timeoutNanos
                       error:(NSError **)error;
- (instancetype)initWithURL:(NSURL *)url
          scanPacketDuration:(BOOL)scanPacketDuration
            includeContainerMetadata:(BOOL)includeContainerMetadata
                   ioTimeout:(NSTimeInterval)ioTimeout
                       error:(NSError **)error;
@end

static uint16_t FFmpegReadLittleEndian16(const uint8_t *bytes) {
    return (uint16_t)bytes[0] | ((uint16_t)bytes[1] << 8);
}

static uint32_t FFmpegReadLittleEndian32(const uint8_t *bytes) {
    return (uint32_t)bytes[0]
        | ((uint32_t)bytes[1] << 8)
        | ((uint32_t)bytes[2] << 16)
        | ((uint32_t)bytes[3] << 24);
}

/// PCM samples can contain repeated DTS sync words. The parser also validates
/// the frame headers, including sample rate, block count and reserved bits.
static BOOL FFmpegPayloadHasValidDTSFrames(const uint8_t *bytes, NSUInteger length) {
    if (length > INT_MAX - AV_INPUT_BUFFER_PADDING_SIZE) return NO;
    AVCodecParserContext *parser = av_parser_init(AV_CODEC_ID_DTS);
    AVCodecContext *context = avcodec_alloc_context3(NULL);
    uint8_t *padded = av_mallocz(length + AV_INPUT_BUFFER_PADDING_SIZE);
    BOOL found = NO;
    if (parser && context && padded) {
        memcpy(padded, bytes, length);
        context->codec_type = AVMEDIA_TYPE_AUDIO;
        context->codec_id = AV_CODEC_ID_DTS;
        NSUInteger offset = 0;
        NSUInteger validFrames = 0;
        while (offset <= length) {
            uint8_t *packet = NULL;
            int packetSize = 0;
            BOOL flushing = offset == length;
            int consumed = av_parser_parse2(parser, context, &packet, &packetSize,
                flushing ? NULL : padded + offset, (int)(length - offset),
                AV_NOPTS_VALUE, AV_NOPTS_VALUE, 0);
            if (consumed < 0) break;
            if (packetSize > 0) {
                validFrames = parser->duration > 0 && context->sample_rate > 0
                    ? validFrames + 1 : 0;
                if (validFrames >= 2) {
                    found = YES;
                    break;
                }
            }
            if (flushing || consumed == 0) break;
            offset += (NSUInteger)consumed;
        }
    }
    av_free(padded);
    avcodec_free_context(&context);
    if (parser) av_parser_close(parser);
    return found;
}

/// Require repeated sync words before invoking the bounded header parser.
static BOOL FFmpegPayloadContainsDTSSync(const uint8_t *bytes, NSUInteger length) {
    if (!bytes || length < 8) return NO;
    static const uint8_t syncWords[][4] = {
        {0x7f, 0xfe, 0x80, 0x01},
        {0xfe, 0x7f, 0x01, 0x80},
        {0x1f, 0xff, 0xe8, 0x00},
        {0xff, 0x1f, 0x00, 0xe8},
    };
    static const NSUInteger minimumFrameSpacing = 64;
    static const NSUInteger maximumFrameSpacing = 32 * 1024;
    NSUInteger previousOffsets[sizeof(syncWords) / sizeof(syncWords[0])];
    for (NSUInteger index = 0; index < sizeof(previousOffsets) / sizeof(previousOffsets[0]); index++) {
        previousOffsets[index] = NSNotFound;
    }

    for (NSUInteger offset = 0; offset + 4 <= length; offset++) {
        for (NSUInteger word = 0; word < sizeof(syncWords) / sizeof(syncWords[0]); word++) {
            if (memcmp(bytes + offset, syncWords[word], 4) != 0) continue;
            NSUInteger previous = previousOffsets[word];
            if (previous != NSNotFound) {
                NSUInteger distance = offset - previous;
                if (distance >= minimumFrameSpacing && distance <= maximumFrameSpacing) {
                    return FFmpegPayloadHasValidDTSFrames(bytes, length);
                }
            }
            previousOffsets[word] = offset;
            offset += 3;
            break;
        }
    }
    return NO;
}

/// Returns whether a RIFF/WAVE prefix is a plausible DTS-CD image. DTS-CD is
/// stored as a stereo 16-bit PCM carrier; scanning the whole file prefix used to
/// find false sync words in cover-art/metadata and even classified ordinary
/// multichannel PCM WAV files as DTS. Only the declared audio `data` chunk is
/// inspected now.
static BOOL FFmpegWAVEContainsDTSSync(const uint8_t *bytes, NSUInteger length) {
    if (!bytes || length < 12
        || memcmp(bytes, "RIFF", 4) != 0
        || memcmp(bytes + 8, "WAVE", 4) != 0) {
        return NO;
    }

    BOOL hasFormat = NO;
    uint16_t audioFormat = 0;
    uint16_t channelCount = 0;
    uint32_t sampleRate = 0;
    uint16_t bitDepth = 0;
    NSUInteger cursor = 12;
    while (cursor <= length - 8) {
        const uint8_t *chunk = bytes + cursor;
        uint32_t declaredSize = FFmpegReadLittleEndian32(chunk + 4);
        NSUInteger payloadStart = cursor + 8;
        NSUInteger available = length - payloadStart;
        NSUInteger payloadLength = MIN((NSUInteger)declaredSize, available);

        if (memcmp(chunk, "fmt ", 4) == 0 && payloadLength >= 16) {
            audioFormat = FFmpegReadLittleEndian16(bytes + payloadStart);
            channelCount = FFmpegReadLittleEndian16(bytes + payloadStart + 2);
            sampleRate = FFmpegReadLittleEndian32(bytes + payloadStart + 4);
            bitDepth = FFmpegReadLittleEndian16(bytes + payloadStart + 14);
            hasFormat = YES;
        } else if (memcmp(chunk, "data", 4) == 0) {
            // 0x0008 (WAVE_FORMAT_DTS) and 0x2001 (WAVE_FORMAT_DTS2) are
            // explicit DTS-in-WAVE tags emitted by common muxers. DTS-CD
            // images may instead claim to be ordinary stereo PCM (0x0001)
            // or extensible PCM (0xfffe), so keep the tighter carrier guard
            // for those ambiguous formats.
            BOOL isExplicitDTS = audioFormat == 0x0008 || audioFormat == 0x2001;
            BOOL isPCMCarrier = audioFormat == 1 || audioFormat == 0xfffe;
            BOOL plausiblePCMCarrier = isPCMCarrier
                && channelCount == 2
                && bitDepth == 16;
            BOOL plausibleDTSCD = hasFormat
                && (isExplicitDTS || plausiblePCMCarrier)
                && sampleRate >= 32000
                && sampleRate <= 96000;
            return plausibleDTSCD
                && FFmpegPayloadContainsDTSSync(bytes + payloadStart, payloadLength);
        }

        uint64_t paddedSize = (uint64_t)declaredSize + (declaredSize & 1u);
        uint64_t next = (uint64_t)payloadStart + paddedSize;
        if (next > length || next > NSUIntegerMax) break;
        cursor = (NSUInteger)next;
    }
    return NO;
}

static BOOL FFmpegFormatRequiresPacketScanSeek(const AVInputFormat *iformat,
                                               AVStream *stream,
                                               NSInteger bitRateKbps,
                                               BOOL containsDTSSync) {
    if (containsDTSSync) return YES;
    if (!iformat) return YES;
    if (iformat->name && av_match_name(iformat->name, "dts,dtshd,mlp,truehd,aac,ac3,eac3,shn,qoa")) {
        return YES;
    }
    if ((iformat->flags & AVFMT_GENERIC_INDEX) && bitRateKbps <= 0 &&
        (!stream || avformat_index_get_entries_count(stream) <= 1)) {
        return YES;
    }
    return NO;
}

@implementation FFmpegDecoderBridge {
    AV3AAudioReader *_vivid;
    NSURL *_url;
    const AVInputFormat *_forcedInputFormat;
    BOOL _containsDTSSync;
    AVFormatContext *_formatContext;
    AVIOContext *_customIOContext;
    FFmpegStreamReadBlock _streamReadBlock;
    NSError *_streamReadError;
    AVCodecContext *_codecContext;
    AVPacket *_packet;
    AVFrame *_frame;
    SwrContext *_resampler;
    NSInteger _maximumOutputChannels;
    AVChannelLayout _resamplerInputLayout;
    enum AVSampleFormat _resamplerInputFormat;
    int _resamplerInputRate;
    NSInteger _audioStreamIndex;
    BOOL _inputEnded;
    BOOL _flushSent;
    BOOL _decoderEnded;
    BOOL _packetPending;
    BOOL _usesSyntheticTimestamps;
    NSTimeInterval _syntheticTimeSeconds;
    FFmpegAudioReadResult *_pendingSeekResult;
    FFmpegAudioFileInfo *_fileInfo;
    FFmpegInterruptState _interruptState;
    uint64_t _ioTimeoutNanos;
}

+ (BOOL)hasMPEGAudioFramesWithReader:(NSData * _Nullable (NS_NOESCAPE ^)(NSInteger, NSInteger))reader {
    NSData *header = reader(0, 10);
    if (header.length != 10) return NO;
    const uint8_t *bytes = header.bytes;
    NSInteger audioOffset = 0;
    if (memcmp(bytes, "ID3", 3) == 0) {
        if (bytes[3] < 2 || bytes[3] > 4 || bytes[4] == 0xff
            || ((bytes[6] | bytes[7] | bytes[8] | bytes[9]) & 0x80) != 0) return NO;
        const uint8_t allowedFlags[] = { 0xc0, 0xe0, 0xf0 };
        if (bytes[5] & ~allowedFlags[bytes[3] - 2]) return NO;
        NSInteger tagSize = (bytes[6] << 21) | (bytes[7] << 14) | (bytes[8] << 7) | bytes[9];
        audioOffset = 10 + tagSize + ((bytes[5] & 0x10) ? 10 : 0);
    } else if (bytes[0] != 0xff || (bytes[1] & 0xe0) != 0xe0 || (bytes[1] & 0x06) == 0) {
        return NO;
    }

    const NSInteger window = 32 * 1024;
    NSData *payload = reader(audioOffset, window);
    if (!payload.length || payload.length > window) return NO;
    // Supplying neither a filename nor a MIME type makes the demuxer earn its
    // probe score from consecutive MPEG frames. ID3 alone also occurs on FLAC.
    NSMutableData *padded = [NSMutableData dataWithLength:payload.length + AVPROBE_PADDING_SIZE];
    memcpy(padded.mutableBytes, payload.bytes, payload.length);
    AVProbeData probe = { .filename = "", .buf = padded.mutableBytes, .buf_size = (int)payload.length };
    int score = 0;
    const AVInputFormat *format = av_probe_input_format3(&probe, 1, &score);
    return format && format == av_find_input_format("mp3") && score > AVPROBE_SCORE_RETRY;
}

+ (BOOL)dataContainsDTSSync:(NSData *)data {
    if (data.length < 8) return NO;
    const uint8_t *bytes = data.bytes;
    if (data.length >= 12
        && memcmp(bytes, "RIFF", 4) == 0
        && memcmp(bytes + 8, "WAVE", 4) == 0) {
        return FFmpegWAVEContainsDTSSync(bytes, data.length);
    }
    // Preserve support for raw/mislabeled DTS payloads without a WAVE header.
    return FFmpegPayloadContainsDTSSync(bytes, data.length);
}

+ (NSNumber *)DTSSyncResultForURL:(NSURL *)url error:(NSError **)error {
    FFmpegInterruptState interruptState;
    atomic_init(&interruptState.cancelled, false);
    atomic_init(&interruptState.timedOut, false);
    atomic_init(&interruptState.deadlineNanos, 0);
    uint64_t timeoutNanos = (uint64_t)llround(
        FFmpegDefaultIOTimeout * 1000000000.0
    );
    BOOL result = [self URLContainsDTSSync:url
                           interruptState:&interruptState
                              timeoutNanos:timeoutNanos
                                      error:error];
    return error && *error ? nil : @(result);
}

+ (BOOL)URLContainsDTSSync:(NSURL *)url
            interruptState:(FFmpegInterruptState *)interruptState
               timeoutNanos:(uint64_t)timeoutNanos
                       error:(NSError **)error {
    if (!url.isFileURL) return NO;
    AVIOInterruptCB interrupt = {
        .callback = FFmpegInterruptCallback,
        .opaque = interruptState,
    };
    AVIOContext *input = NULL;
    FFmpegBeginInterruptibleOperation(interruptState, timeoutNanos);
    int openResult = avio_open2(
        &input, url.fileSystemRepresentation, AVIO_FLAG_READ, &interrupt, NULL
    );
    if (openResult < 0 || !input) {
        if (error) *error = FFmpegOperationError(
            openResult < 0 ? openResult : AVERROR(EIO),
            @"Opening audio header",
            interruptState
        );
        avio_closep(&input);
        return NO;
    }

    const int prefixLimit = 256 * 1024;
    NSMutableData *prefix = [NSMutableData dataWithLength:(NSUInteger)prefixLimit];
    int totalRead = 0;
    int readResult = 0;
    while (totalRead < prefixLimit) {
        readResult = avio_read_partial(
            input,
            (uint8_t *)prefix.mutableBytes + totalRead,
            prefixLimit - totalRead
        );
        if (readResult <= 0) break;
        totalRead += readResult;
    }
    avio_closep(&input);
    BOOL interrupted = atomic_load_explicit(&interruptState->timedOut, memory_order_acquire)
        || atomic_load_explicit(&interruptState->cancelled, memory_order_acquire);
    if (interrupted || (readResult < 0 && readResult != AVERROR_EOF)) {
        if (error) *error = FFmpegOperationError(
            readResult < 0 ? readResult : AVERROR_EXIT,
            @"Reading audio header",
            interruptState
        );
        return NO;
    }
    prefix.length = (NSUInteger)MAX(0, totalRead);
    return [self dataContainsDTSSync:prefix];
}

+ (NSNumber *)decodeSupportForURL:(NSURL *)url error:(NSError **)error {
    if (!url.isFileURL) return @NO;
    FFmpegDecoderBridge *decoder = [[FFmpegDecoderBridge alloc] initWithURL:url error:error];
    if (!decoder) return nil;
    return @YES;
}

+ (FFmpegAudioFileInfo *)probeURL:(NSURL *)url error:(NSError **)error {
    FFmpegDecoderBridge *decoder = [[FFmpegDecoderBridge alloc]
        initWithURL:url
        scanPacketDuration:YES
        includeContainerMetadata:NO
        ioTimeout:FFmpegDefaultIOTimeout
        error:error];
    return decoder.fileInfo;
}

+ (FFmpegAudioFileInfo *)probeMetadataForURL:(NSURL *)url error:(NSError **)error {
    FFmpegDecoderBridge *decoder = [[FFmpegDecoderBridge alloc]
        initWithURL:url
        scanPacketDuration:YES
        includeContainerMetadata:YES
        ioTimeout:FFmpegDefaultIOTimeout
        error:error];
    return decoder.fileInfo;
}

- (instancetype)initWithURL:(NSURL *)url error:(NSError **)error {
    return [self initWithURL:url ioTimeout:FFmpegDefaultIOTimeout error:error];
}

- (instancetype)initWithURL:(NSURL *)url
       maximumOutputChannels:(NSInteger)maximumOutputChannels
                       error:(NSError **)error {
    self = [self initWithURL:url error:error];
    if (self) {
        _maximumOutputChannels = maximumOutputChannels;
        _vivid.maximumChannels = maximumOutputChannels;
    }
    return self;
}

- (instancetype)initWithURL:(NSURL *)url
                   ioTimeout:(NSTimeInterval)ioTimeout
                       error:(NSError **)error {
    return [self initWithURL:url
          scanPacketDuration:NO
            includeContainerMetadata:NO
                   ioTimeout:ioTimeout
                       error:error];
}

- (const AVInputFormat *)verifiedMPEGFormatForURL:(NSURL *)url {
    NSNumber *regularFile = nil;
    if (!url.isFileURL || ![url getResourceValue:&regularFile forKey:NSURLIsRegularFileKey error:nil]
        || !regularFile.boolValue) return NULL;
    AVIOInterruptCB interrupt = { .callback = FFmpegInterruptCallback, .opaque = &_interruptState };
    AVIOContext *input = NULL;
    FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
    if (avio_open2(&input, url.fileSystemRepresentation, AVIO_FLAG_READ, &interrupt, NULL) < 0) return NULL;
    BOOL matched = [FFmpegDecoderBridge hasMPEGAudioFramesWithReader:^NSData *(NSInteger offset, NSInteger length) {
        if (avio_seek(input, offset, SEEK_SET) != offset) return nil;
        NSMutableData *data = [NSMutableData dataWithLength:length];
        int count = avio_read(input, data.mutableBytes, (int)length);
        if (count <= 0) return nil;
        data.length = count;
        return data;
    }];
    avio_closep(&input);
    return matched ? av_find_input_format("mp3") : NULL;
}

- (int)openAudioStreamForURL:(NSURL *)url
                 inputFormat:(const AVInputFormat *)inputFormat
                       codec:(const AVCodec **)codec
                       error:(NSError **)error {
    _formatContext = avformat_alloc_context();
    if (!_formatContext) {
        *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate input context");
        return AVERROR(ENOMEM);
    }
    _formatContext->interrupt_callback.callback = FFmpegInterruptCallback;
    _formatContext->interrupt_callback.opaque = &_interruptState;
    FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
    int result = avformat_open_input(&_formatContext, url.fileSystemRepresentation, inputFormat, NULL);
    if (result < 0) {
        *error = FFmpegOperationError(result, @"Opening audio file", &_interruptState);
        return result;
    }
    // MOV has already indexed the samples. The bundled libavcodec does not
    // register AV3A, so requesting a decoder from av_find_best_stream fails.
    int primary = av_find_best_stream(_formatContext, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    if (primary >= 0 && _formatContext->streams[primary]->codecpar->codec_tag == MKTAG('a','v','3','a')) {
        _vivid = [[AV3AAudioReader alloc] initWithContainer:_formatContext stream:primary];
        if (_vivid) return primary;
        *error = FFmpegError(AVERROR_INVALIDDATA, @"Invalid AV3A audio track");
        return AVERROR_INVALIDDATA;
    }
    FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
    result = avformat_find_stream_info(_formatContext, NULL);
    if (result < 0) {
        *error = FFmpegOperationError(result, @"Reading stream information", &_interruptState);
        return result;
    }
    result = av_find_best_stream(_formatContext, AVMEDIA_TYPE_AUDIO, -1, -1, codec, 0);
    if (result < 0 || !*codec) {
        result = result < 0 ? result : AVERROR_DECODER_NOT_FOUND;
        *error = FFmpegError(result, @"No supported audio stream");
    }
    return result;
}

- (instancetype)initWithURL:(NSURL *)url
          scanPacketDuration:(BOOL)scanPacketDuration
            includeContainerMetadata:(BOOL)includeContainerMetadata
                   ioTimeout:(NSTimeInterval)ioTimeout
                       error:(NSError **)error {
    self = [super init];
    if (!self) return nil;

    NSTimeInterval boundedTimeout = isfinite(ioTimeout)
        ? MIN(MAX(ioTimeout, 0.1), 3600.0)
        : FFmpegDefaultIOTimeout;
    _ioTimeoutNanos = (uint64_t)llround(boundedTimeout * 1000000000.0);
    atomic_init(&_interruptState.cancelled, false);
    atomic_init(&_interruptState.timedOut, false);
    atomic_init(&_interruptState.deadlineNanos, 0);
    _url = [url copy];
    _audioStreamIndex = -1;
    _resamplerInputFormat = AV_SAMPLE_FMT_NONE;
    av_channel_layout_uninit(&_resamplerInputLayout);

    if ([url.pathExtension.lowercaseString isEqualToString:@"av3a"]) {
        FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
        AVIOInterruptCB cb = {FFmpegInterruptCallback, &_interruptState};
        _vivid = [[AV3AAudioReader alloc] initWithRawURL:url interrupt:cb];
        if (_vivid) {
            _fileInfo = _vivid.fileInfo;
            return self;
        }
    }
    const AVInputFormat *forcedInputFormat = NULL;
    NSError *headerError = nil;
    BOOL containsDTSSync = NO;
    NSString *lowerExt = [url.pathExtension lowercaseString] ?: @"";
    if ([lowerExt isEqualToString:@"wav"] ||
        [lowerExt isEqualToString:@"wave"] ||
        [lowerExt isEqualToString:@"bwf"] ||
        [lowerExt isEqualToString:@"bin"] ||
        lowerExt.length == 0) {
        containsDTSSync = [[self class] URLContainsDTSSync:url
                                           interruptState:&_interruptState
                                              timeoutNanos:_ioTimeoutNanos
                                                      error:&headerError];
    }
    if (headerError) {
        if (error) *error = headerError;
        [self closeDecoder];
        return nil;
    }
    if (containsDTSSync) {
        // DTS-CD images are formally PCM WAV files. Force the raw DTS demuxer;
        // its parser scans through the RIFF prefix to the first valid sync word.
        forcedInputFormat = av_find_input_format("dts");
    }
    if (atomic_load_explicit(&_interruptState.timedOut, memory_order_acquire) ||
        atomic_load_explicit(&_interruptState.cancelled, memory_order_acquire)) {
        if (error) *error = FFmpegOperationError(
            AVERROR_EXIT, @"Reading audio header", &_interruptState
        );
        [self closeDecoder];
        return nil;
    }

    const AVCodec *codec = NULL;
    NSError *openError = nil;
    int result = [self openAudioStreamForURL:url inputFormat:forcedInputFormat codec:&codec error:&openError];
    BOOL formatError = result == AVERROR_INVALIDDATA || result == AVERROR_STREAM_NOT_FOUND
        || result == AVERROR_DEMUXER_NOT_FOUND || result == AVERROR_DECODER_NOT_FOUND || result == AVERROR_EOF;
    if (!forcedInputFormat && formatError && !FFmpegInterruptCallback(&_interruptState)) {
        avformat_close_input(&_formatContext);
        forcedInputFormat = [self verifiedMPEGFormatForURL:url];
        if (FFmpegInterruptCallback(&_interruptState)) {
            openError = FFmpegOperationError(AVERROR_EXIT, @"Reading audio header", &_interruptState);
        } else if (forcedInputFormat) {
            result = [self openAudioStreamForURL:url inputFormat:forcedInputFormat codec:&codec error:&openError];
        }
    }
    if (result < 0) {
        if (error) *error = openError;
        [self closeDecoder];
        return nil;
    }
    _forcedInputFormat = forcedInputFormat;
    _containsDTSSync = containsDTSSync;
    _audioStreamIndex = result;
    AVStream *stream = _formatContext->streams[_audioStreamIndex];
    if (_vivid) {
        _fileInfo = _vivid.fileInfo;
        if (includeContainerMetadata) {
            NSMutableArray *tags = [NSMutableArray array];
            FFmpegAppendTags(_formatContext->metadata, tags);
            FFmpegAppendTags(stream->metadata, tags);
            _fileInfo.tags = tags;
            _fileInfo.coverArtData = FFmpegAttachedPicture(_formatContext);
        }
        return self;
    }
    _codecContext = avcodec_alloc_context3(codec);
    if (!_codecContext) {
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate decoder");
        [self closeDecoder];
        return nil;
    }
    result = avcodec_parameters_to_context(_codecContext, stream->codecpar);
    if (result < 0) {
        if (error) *error = FFmpegError(result, @"Unable to configure decoder");
        [self closeDecoder];
        return nil;
    }
    _codecContext->request_sample_fmt = AV_SAMPLE_FMT_FLTP;
    result = avcodec_open2(_codecContext, codec, NULL);
    if (result < 0) {
        if (error) *error = FFmpegError(result, @"Unable to start decoder");
        [self closeDecoder];
        return nil;
    }

    _packet = av_packet_alloc();
    _frame = av_frame_alloc();
    if (!_packet || !_frame) {
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate decode buffers");
        [self closeDecoder];
        return nil;
    }

    _fileInfo = [[FFmpegAudioFileInfo alloc] init];
    _fileInfo.sampleRate = _codecContext->sample_rate > 0
        ? _codecContext->sample_rate : stream->codecpar->sample_rate;
    _fileInfo.channelCount = _codecContext->ch_layout.nb_channels > 0
        ? _codecContext->ch_layout.nb_channels : stream->codecpar->ch_layout.nb_channels;
    int bitDepth = _codecContext->bits_per_raw_sample;
    if (bitDepth <= 0) bitDepth = _codecContext->bits_per_coded_sample;
    // Several lossless decoders output into a 32-bit sample container even
    // when the source is 24-bit. The codec parameters retain the encoded bit
    // depth, whereas the decoder context may leave it unset.
    if (bitDepth <= 0) bitDepth = stream->codecpar->bits_per_raw_sample;
    if (bitDepth <= 0) bitDepth = stream->codecpar->bits_per_coded_sample;
    if (FFmpegCodecIsDSD(_codecContext->codec_id)) bitDepth = 1;
    _fileInfo.bitDepth = MAX(0, bitDepth);
    int64_t bitRate = _codecContext->bit_rate > 0
        ? _codecContext->bit_rate : stream->codecpar->bit_rate;
    if (bitRate <= 0) bitRate = _formatContext->bit_rate;
    _fileInfo.bitRateKbps = bitRate > 0 ? (NSInteger)(bitRate / 1000) : 0;
    const AVCodecDescriptor *descriptor = avcodec_descriptor_get(_codecContext->codec_id);
    const char *codecName = descriptor ? descriptor->name : codec->name;
    _fileInfo.codecName = codecName ? [NSString stringWithUTF8String:codecName] : @"unknown";
    const char *formatName = _formatContext->iformat ? _formatContext->iformat->name : NULL;
    _fileInfo.formatName = formatName ? [NSString stringWithUTF8String:formatName] : @"unknown";
    _fileInfo.lossless = descriptor && (descriptor->props & AV_CODEC_PROP_LOSSLESS);
    _fileInfo.DSD = FFmpegCodecIsDSD(_codecContext->codec_id);
    if (includeContainerMetadata) {
        NSMutableArray<NSArray<NSString *> *> *tags = [NSMutableArray array];
        FFmpegAppendTags(_formatContext->metadata, tags);
        FFmpegAppendTags(stream->metadata, tags);
        _fileInfo.tags = tags;
        _fileInfo.coverArtData = FFmpegAttachedPicture(_formatContext);
    }

    if (stream->duration != AV_NOPTS_VALUE && stream->duration > 0) {
        _fileInfo.duration = stream->duration * av_q2d(stream->time_base);
    } else if (_formatContext->duration != AV_NOPTS_VALUE && _formatContext->duration > 0) {
        _fileInfo.duration = (NSTimeInterval)_formatContext->duration / AV_TIME_BASE;
    } else if (_fileInfo.bitRateKbps > 0) {
        NSNumber *fileSize = nil;
        [url getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil];
        if (fileSize.longLongValue > 0) {
            _fileInfo.duration = (NSTimeInterval)fileSize.longLongValue * 8.0 /
                ((NSTimeInterval)_fileInfo.bitRateKbps * 1000.0);
        }
    }
    if (scanPacketDuration &&
        (!isfinite(_fileInfo.duration) || _fileInfo.duration <= 0)) {
        int packetDurationError = 0;
        _fileInfo.duration = FFmpegPacketDuration(
            url, forcedInputFormat, &_interruptState, _ioTimeoutNanos,
            &packetDurationError
        );
        if (packetDurationError < 0) {
            if (error) *error = FFmpegOperationError(
                packetDurationError,
                @"Reading packet timeline",
                &_interruptState
            );
            [self closeDecoder];
            return nil;
        }
    }
    return self;
}

static int FFmpegStreamAVIORead(void *opaque, uint8_t *buf, int buf_size) {
    FFmpegDecoderBridge *bridge = (__bridge FFmpegDecoderBridge *)opaque;
    if (!bridge || buf_size <= 0) return AVERROR_EOF;
    return [bridge readLiveStreamBytes:buf maxLength:buf_size];
}

- (int)readLiveStreamBytes:(uint8_t *)buffer maxLength:(int)maxLength {
    if (atomic_load_explicit(&_interruptState.cancelled, memory_order_acquire)) {
        return AVERROR_EXIT;
    }
    if (!_streamReadBlock) return AVERROR_EOF;
    BOOL atEOF = NO;
    NSError *readError = nil;
    NSData *chunk = _streamReadBlock(maxLength, &atEOF, &readError);
    if (atomic_load_explicit(&_interruptState.cancelled, memory_order_acquire)) {
        return AVERROR_EXIT;
    }
    if (readError) {
        _streamReadError = readError;
        return AVERROR(EIO);
    }
    if (chunk.length > 0) {
        NSUInteger count = MIN(chunk.length, (NSUInteger)maxLength);
        memcpy(buffer, chunk.bytes, count);
        return (int)count;
    }
    return atEOF ? AVERROR_EOF : AVERROR(EAGAIN);
}

- (nullable instancetype)initWithStreamReadBlock:(FFmpegStreamReadBlock)readBlock
                                      formatHint:(nullable NSString *)formatHint
                                       ioTimeout:(NSTimeInterval)ioTimeout
                                           error:(NSError **)error {
    self = [super init];
    if (!self) return nil;

    NSTimeInterval boundedTimeout = isfinite(ioTimeout)
        ? MIN(MAX(ioTimeout, 0.1), 3600.0)
        : FFmpegDefaultIOTimeout;
    _ioTimeoutNanos = (uint64_t)llround(boundedTimeout * 1000000000.0);
    atomic_init(&_interruptState.cancelled, false);
    atomic_init(&_interruptState.timedOut, false);
    atomic_init(&_interruptState.deadlineNanos, 0);
    _audioStreamIndex = -1;
    _resamplerInputFormat = AV_SAMPLE_FMT_NONE;
    av_channel_layout_uninit(&_resamplerInputLayout);
    _streamReadBlock = [readBlock copy];

    static const int kLiveIOBufferSize = 32768;
    uint8_t *ioBuffer = av_malloc(kLiveIOBufferSize);
    if (!ioBuffer) {
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate live stream buffer");
        [self closeDecoder];
        return nil;
    }
    _customIOContext = avio_alloc_context(
        ioBuffer,
        kLiveIOBufferSize,
        0,
        (__bridge void *)self,
        FFmpegStreamAVIORead,
        NULL,
        NULL
    );
    if (!_customIOContext) {
        av_free(ioBuffer);
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to create live stream IO context");
        [self closeDecoder];
        return nil;
    }
    _customIOContext->seekable = 0;

    _formatContext = avformat_alloc_context();
    if (!_formatContext) {
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate input context");
        [self closeDecoder];
        return nil;
    }
    _formatContext->pb = _customIOContext;
    _formatContext->flags |= AVFMT_FLAG_CUSTOM_IO;
    _formatContext->probesize = 65536;
    _formatContext->max_analyze_duration = (int64_t)(1.5 * AV_TIME_BASE);
    _formatContext->interrupt_callback.callback = FFmpegInterruptCallback;
    _formatContext->interrupt_callback.opaque = &_interruptState;

    const AVInputFormat *forcedFormat = formatHint.length > 0
        ? av_find_input_format(formatHint.UTF8String)
        : NULL;
    FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
    int result = avformat_open_input(&_formatContext, "", forcedFormat, NULL);
    if (result < 0) {
        if (error) *error = _streamReadError ?: FFmpegOperationError(result, @"Opening live radio stream", &_interruptState);
        [self closeDecoder];
        return nil;
    }
    FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
    result = avformat_find_stream_info(_formatContext, NULL);
    if (result < 0) {
        if (error) *error = _streamReadError ?: FFmpegOperationError(result, @"Reading live radio stream info", &_interruptState);
        [self closeDecoder];
        return nil;
    }
    const AVCodec *codec = NULL;
    result = av_find_best_stream(_formatContext, AVMEDIA_TYPE_AUDIO, -1, -1, &codec, 0);
    if (result < 0 || !codec) {
        if (error) *error = FFmpegError(result < 0 ? result : AVERROR_DECODER_NOT_FOUND, @"No supported radio audio stream");
        [self closeDecoder];
        return nil;
    }
    _audioStreamIndex = result;
    AVStream *stream = _formatContext->streams[_audioStreamIndex];
    _codecContext = avcodec_alloc_context3(codec);
    if (!_codecContext) {
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate radio decoder");
        [self closeDecoder];
        return nil;
    }
    result = avcodec_parameters_to_context(_codecContext, stream->codecpar);
    if (result < 0) {
        if (error) *error = FFmpegError(result, @"Unable to configure radio decoder");
        [self closeDecoder];
        return nil;
    }
    _codecContext->request_sample_fmt = AV_SAMPLE_FMT_FLTP;
    result = avcodec_open2(_codecContext, codec, NULL);
    if (result < 0) {
        if (error) *error = FFmpegError(result, @"Unable to start radio decoder");
        [self closeDecoder];
        return nil;
    }
    _packet = av_packet_alloc();
    _frame = av_frame_alloc();
    if (!_packet || !_frame) {
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate radio decode buffers");
        [self closeDecoder];
        return nil;
    }

    _fileInfo = [[FFmpegAudioFileInfo alloc] init];
    _fileInfo.sampleRate = _codecContext->sample_rate > 0
        ? _codecContext->sample_rate : stream->codecpar->sample_rate;
    _fileInfo.channelCount = _codecContext->ch_layout.nb_channels > 0
        ? _codecContext->ch_layout.nb_channels : stream->codecpar->ch_layout.nb_channels;
    int64_t bitRate = _codecContext->bit_rate > 0
        ? _codecContext->bit_rate : stream->codecpar->bit_rate;
    if (bitRate <= 0) bitRate = _formatContext->bit_rate;
    _fileInfo.bitRateKbps = bitRate > 0 ? (NSInteger)(bitRate / 1000) : 0;
    const AVCodecDescriptor *descriptor = avcodec_descriptor_get(_codecContext->codec_id);
    const char *codecName = descriptor ? descriptor->name : codec->name;
    _fileInfo.codecName = codecName ? [NSString stringWithUTF8String:codecName] : @"unknown";
    const char *formatName = _formatContext->iformat ? _formatContext->iformat->name : NULL;
    _fileInfo.formatName = formatName ? [NSString stringWithUTF8String:formatName] : @"unknown";
    _fileInfo.lossless = descriptor && (descriptor->props & AV_CODEC_PROP_LOSSLESS);
    _fileInfo.DSD = NO;
    return self;
}

- (void)dealloc { [self closeDecoder]; }
- (FFmpegAudioFileInfo *)fileInfo { return _fileInfo; }

- (void)configureAV3AHeadphones:(BOOL)headphones maximumChannels:(NSInteger)maximumChannels {
    _vivid.headphones = headphones;
    _vivid.maximumChannels = maximumChannels;
    [_vivid prepareOutput];
}

- (FFmpegAudioReadResult *)readNextBufferWithError:(NSError **)error {
    if (_vivid) {
        FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
        return [_vivid read:error];
    }
    if (_pendingSeekResult) {
        FFmpegAudioReadResult *ready = _pendingSeekResult;
        _pendingSeekResult = nil;
        return ready;
    }
    if (_decoderEnded) {
        FFmpegAudioReadResult *ended = [[FFmpegAudioReadResult alloc] init];
        return ended;
    }
    // DTS、TrueHD 这类跳转要重新打开文件;文件已经没了、打不开时解码器是关着的,读下去就是空指针。
    if (!_formatContext || !_codecContext || !_packet || !_frame) {
        if (error) *error = FFmpegError(AVERROR(EINVAL), @"The decoder is closed");
        return nil;
    }

    FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
    while (YES) {
        int result = avcodec_receive_frame(_codecContext, _frame);
        if (result == 0) {
            FFmpegAudioReadResult *readResult = [self PCMBufferForFrame:_frame error:error];
            av_frame_unref(_frame);
            return readResult;
        }
        if (result == AVERROR_EOF) {
            _decoderEnded = YES;
            FFmpegAudioReadResult *ended = [[FFmpegAudioReadResult alloc] init];
            return ended;
        }
        if (result != AVERROR(EAGAIN)) {
            if (error) *error = FFmpegError(result, @"Unable to receive decoded audio");
            return nil;
        }

        if (_inputEnded) {
            if (!_flushSent) {
                result = avcodec_send_packet(_codecContext, NULL);
                _flushSent = YES;
                if (result < 0 && result != AVERROR_EOF) {
                    if (error) *error = FFmpegError(result, @"Unable to flush decoder");
                    return nil;
                }
                continue;
            }
            _decoderEnded = YES;
            FFmpegAudioReadResult *ended = [[FFmpegAudioReadResult alloc] init];
            return ended;
        }

        if (_packetPending) {
            result = avcodec_send_packet(_codecContext, _packet);
            if (result == AVERROR(EAGAIN)) {
                // The decoder still has output to drain. Keep ownership of
                // this packet and retry it after the next receive call.
                continue;
            }
            av_packet_unref(_packet);
            _packetPending = NO;
            if (result == 0) continue;
            if (result == AVERROR(ENOMEM) || result == AVERROR(EINVAL)) {
                if (error) *error = FFmpegError(result, @"Unable to submit audio packet");
                return nil;
            }
            // A corrupt packet is skipped; continue reading the stream.
        }

        while ((result = av_read_frame(_formatContext, _packet)) >= 0) {
            // A packet is concrete forward progress. Give the next blocking
            // read a fresh idle window instead of imposing a total-track cap.
            FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
            if (_packet->stream_index != _audioStreamIndex) {
                av_packet_unref(_packet);
                continue;
            }
            result = avcodec_send_packet(_codecContext, _packet);
            if (result == AVERROR(EAGAIN)) {
                _packetPending = YES;
                break;
            }
            av_packet_unref(_packet);
            if (result == 0) break;
            // Corrupt packets are skipped so a damaged frame doesn't abort a
            // whole album image. Fatal allocator/configuration failures escape.
            if (result == AVERROR(ENOMEM) || result == AVERROR(EINVAL)) {
                if (error) *error = FFmpegError(result, @"Unable to submit audio packet");
                return nil;
            }
        }
        if (result == AVERROR_EOF) _inputEnded = YES;
        else if (result < 0 && result != AVERROR(EAGAIN)) {
            if (error) *error = FFmpegOperationError(
                result, @"Reading audio packet", &_interruptState
            );
            return nil;
        }
    }
}

- (FFmpegAudioReadResult *)PCMBufferForFrame:(AVFrame *)frame error:(NSError **)error {
    int sampleRate = frame->sample_rate > 0 ? frame->sample_rate : _codecContext->sample_rate;
    AVChannelLayout inputLayout = frame->ch_layout;
    AVChannelLayout fallbackLayout = {0};
    if (inputLayout.nb_channels <= 0 || inputLayout.order == AV_CHANNEL_ORDER_UNSPEC) {
        int channels = _codecContext->ch_layout.nb_channels > 0
            ? _codecContext->ch_layout.nb_channels : 2;
        av_channel_layout_default(&fallbackLayout, channels);
        inputLayout = fallbackLayout;
    }

    AVChannelLayout outputLayout = {0};
    int layoutResult = 0;
    if (inputLayout.nb_channels > 2) {
        outputLayout = FFmpegSurroundOutputLayout(&inputLayout, _maximumOutputChannels);
    } else {
        layoutResult = av_channel_layout_copy(&outputLayout, &inputLayout);
    }
    if (layoutResult < 0 || outputLayout.nb_channels <= 0) {
        av_channel_layout_uninit(&fallbackLayout);
        av_channel_layout_uninit(&outputLayout);
        if (error) *error = FFmpegError(layoutResult < 0 ? layoutResult : AVERROR(EINVAL),
                                        @"Unable to configure PCM output layout");
        return nil;
    }

    enum AVSampleFormat inputFormat = (enum AVSampleFormat)frame->format;
    BOOL layoutChanged = _resamplerInputLayout.nb_channels <= 0 ||
        av_channel_layout_compare(&_resamplerInputLayout, &inputLayout) != 0;
    if (!_resampler || inputFormat != _resamplerInputFormat ||
        sampleRate != _resamplerInputRate || layoutChanged) {
        swr_free(&_resampler);
        av_channel_layout_uninit(&_resamplerInputLayout);
        av_channel_layout_copy(&_resamplerInputLayout, &inputLayout);
        int result = swr_alloc_set_opts2(&_resampler,
                                         &outputLayout, AV_SAMPLE_FMT_FLTP, sampleRate,
                                         &inputLayout, inputFormat, sampleRate,
                                         0, NULL);
        // `swr_alloc_set_opts2` builds FFmpeg's standard, normalized matrix for
        // this explicit input/output layout. Do not install a second manual
        // matrix here: the simulator FFmpeg slice corrupted long 5.1 DTS frame
        // ownership after repeated conversions, later crashing in
        // `av_frame_unref`. The standard matrix still folds centre/surround
        // channels into stereo; the centre-only smoke fixture guards that.
        if (result >= 0) result = swr_init(_resampler);
        if (result < 0) {
            av_channel_layout_uninit(&fallbackLayout);
            av_channel_layout_uninit(&outputLayout);
            if (error) *error = FFmpegError(result, @"Unable to configure PCM converter");
            return nil;
        }
        _resamplerInputFormat = inputFormat;
        _resamplerInputRate = sampleRate;
    }

    int channels = outputLayout.nb_channels;
    int capacity = swr_get_out_samples(_resampler, frame->nb_samples);
    if (capacity < frame->nb_samples) capacity = frame->nb_samples;
    AVAudioChannelLayout *channelLayout = FFmpegAudioChannelLayout(&outputLayout);
    AVAudioFormat *format = channelLayout ? [[AVAudioFormat alloc]
        initWithCommonFormat:AVAudioPCMFormatFloat32
                  sampleRate:sampleRate
                 interleaved:NO
                channelLayout:channelLayout] : nil;
    if (!format) {
        av_channel_layout_uninit(&fallbackLayout);
        av_channel_layout_uninit(&outputLayout);
        if (error) *error = FFmpegError(AVERROR(EINVAL), @"Unsupported PCM channel layout");
        return nil;
    }
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc]
        initWithPCMFormat:format frameCapacity:(AVAudioFrameCount)capacity];
    if (!buffer || !buffer.floatChannelData) {
        av_channel_layout_uninit(&fallbackLayout);
        av_channel_layout_uninit(&outputLayout);
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate PCM buffer");
        return nil;
    }

    uint8_t **outputData = av_calloc((size_t)channels, sizeof(*outputData));
    if (!outputData) {
        av_channel_layout_uninit(&fallbackLayout);
        av_channel_layout_uninit(&outputLayout);
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate PCM planes");
        return nil;
    }
    for (int channel = 0; channel < channels; channel++) {
        outputData[channel] = (uint8_t *)buffer.floatChannelData[channel];
    }
    const uint8_t **inputData = (const uint8_t **)frame->extended_data;
    int converted = swr_convert(_resampler, outputData, capacity,
                                inputData, frame->nb_samples);
    av_free(outputData);
    av_channel_layout_uninit(&fallbackLayout);
    av_channel_layout_uninit(&outputLayout);
    if (converted < 0) {
        if (error) *error = FFmpegError(converted, @"Unable to convert decoded PCM");
        return nil;
    }
    buffer.frameLength = (AVAudioFrameCount)converted;

    FFmpegAudioReadResult *result = [[FFmpegAudioReadResult alloc] init];
    result.buffer = buffer;
    const NSTimeInterval frameDuration = sampleRate > 0
        ? ((NSTimeInterval)converted / (NSTimeInterval)sampleRate)
        : 0.0;
    int64_t timestamp = frame->best_effort_timestamp;
    if (!_usesSyntheticTimestamps && timestamp != AV_NOPTS_VALUE) {
        result.presentationTime = timestamp *
            av_q2d(_formatContext->streams[_audioStreamIndex]->time_base);
        result.hasPresentationTime = YES;
        _syntheticTimeSeconds = result.presentationTime + frameDuration;
    } else {
        result.presentationTime = _syntheticTimeSeconds;
        result.hasPresentationTime = YES;
        _syntheticTimeSeconds += frameDuration;
    }
    return result;
}

- (BOOL)reopenAtBeginningWithError:(NSError **)error {
    if (!_url) {
        if (error) *error = FFmpegError(AVERROR(EINVAL), @"Missing audio URL for seek");
        return NO;
    }
    FFmpegAudioFileInfo *savedInfo = _fileInfo;
    [self closeDecoder];
    _fileInfo = savedInfo;
    _audioStreamIndex = -1;
    _resamplerInputFormat = AV_SAMPLE_FMT_NONE;
    _resamplerInputRate = 0;
    _inputEnded = NO;
    _flushSent = NO;
    _decoderEnded = NO;
    _packetPending = NO;
    _pendingSeekResult = nil;
    _usesSyntheticTimestamps = YES;
    _syntheticTimeSeconds = 0.0;

    const AVCodec *codec = NULL;
    NSError *openError = nil;
    int result = [self openAudioStreamForURL:_url inputFormat:_forcedInputFormat codec:&codec error:&openError];
    if (result < 0) {
        if (error) *error = openError;
        [self closeDecoder];
        return NO;
    }
    _audioStreamIndex = result;
    AVStream *stream = _formatContext->streams[_audioStreamIndex];
    _codecContext = avcodec_alloc_context3(codec);
    if (!_codecContext) {
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate decoder");
        [self closeDecoder];
        return NO;
    }
    result = avcodec_parameters_to_context(_codecContext, stream->codecpar);
    if (result < 0) {
        if (error) *error = FFmpegError(result, @"Unable to configure decoder");
        [self closeDecoder];
        return NO;
    }
    _codecContext->request_sample_fmt = AV_SAMPLE_FMT_FLTP;
    result = avcodec_open2(_codecContext, codec, NULL);
    if (result < 0) {
        if (error) *error = FFmpegError(result, @"Unable to start decoder");
        [self closeDecoder];
        return NO;
    }
    _packet = av_packet_alloc();
    _frame = av_frame_alloc();
    if (!_packet || !_frame) {
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate decode buffers");
        [self closeDecoder];
        return NO;
    }
    return YES;
}

- (BOOL)seekByScanningPacketsToTime:(NSTimeInterval)time error:(NSError **)error {
    if (![self reopenAtBeginningWithError:error]) return NO;
    const NSTimeInterval targetSeconds = MAX(0.0, time);
    if (targetSeconds <= 0.0) return YES;

    AVStream *stream = _formatContext->streams[_audioStreamIndex];
    AVRational timeBase = stream->time_base;
    AVPacket *preroll = av_packet_alloc();
    if (!preroll) {
        if (error) *error = FFmpegError(AVERROR(ENOMEM), @"Unable to allocate preroll packet");
        return NO;
    }

    BOOL hasPreroll = NO;
    NSTimeInterval prerollStartSeconds = 0.0;
    NSTimeInterval accumulatedSeconds = 0.0;
    int result = 0;

    FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
    while ((result = av_read_frame(_formatContext, _packet)) >= 0) {
        FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
        if (_packet->stream_index != _audioStreamIndex) {
            av_packet_unref(_packet);
            continue;
        }
        if (_packet->duration > 0 && timeBase.den > 0) {
            const NSTimeInterval packetSeconds = (NSTimeInterval)_packet->duration * av_q2d(timeBase);
            if (accumulatedSeconds + packetSeconds <= targetSeconds) {
                av_packet_unref(preroll);
                av_packet_move_ref(preroll, _packet);
                hasPreroll = YES;
                prerollStartSeconds = accumulatedSeconds;
                accumulatedSeconds += packetSeconds;
                continue;
            }
            _packetPending = YES;
            break;
        }

        hasPreroll = NO;
        av_packet_unref(preroll);
        int sendResult = avcodec_send_packet(_codecContext, _packet);
        av_packet_unref(_packet);
        if (sendResult == AVERROR(ENOMEM) || sendResult == AVERROR(EINVAL)) {
            av_packet_free(&preroll);
            if (error) *error = FFmpegError(sendResult, @"Unable to submit audio packet during seek");
            return NO;
        }
        while (avcodec_receive_frame(_codecContext, _frame) == 0) {
            int frameRate = _frame->sample_rate > 0 ? _frame->sample_rate
                : (_codecContext->sample_rate > 0 ? _codecContext->sample_rate : stream->codecpar->sample_rate);
            const NSTimeInterval frameSeconds = frameRate > 0
                ? ((NSTimeInterval)_frame->nb_samples / (NSTimeInterval)frameRate)
                : 0.0;
            if (accumulatedSeconds + frameSeconds <= targetSeconds) {
                accumulatedSeconds += frameSeconds;
                av_frame_unref(_frame);
                continue;
            }
            _syntheticTimeSeconds = accumulatedSeconds;
            FFmpegAudioReadResult *ready = [self PCMBufferForFrame:_frame error:error];
            av_frame_unref(_frame);
            av_packet_free(&preroll);
            if (!ready) return NO;
            _pendingSeekResult = ready;
            return YES;
        }
    }

    if (result == AVERROR_EOF) {
        _inputEnded = YES;
        hasPreroll = NO;
    } else if (result < 0 && !_packetPending) {
        av_packet_free(&preroll);
        if (error) *error = FFmpegOperationError(result, @"Seeking audio packets", &_interruptState);
        return NO;
    }

    if (hasPreroll) {
        NSTimeInterval cursor = prerollStartSeconds;
        if (avcodec_send_packet(_codecContext, preroll) == 0) {
            while (avcodec_receive_frame(_codecContext, _frame) == 0) {
                int frameRate = _frame->sample_rate > 0 ? _frame->sample_rate
                    : (_codecContext->sample_rate > 0 ? _codecContext->sample_rate : stream->codecpar->sample_rate);
                if (frameRate > 0) {
                    cursor += (NSTimeInterval)_frame->nb_samples / (NSTimeInterval)frameRate;
                }
                av_frame_unref(_frame);
            }
        }
        _syntheticTimeSeconds = MIN(accumulatedSeconds, MAX(prerollStartSeconds, cursor));
    } else {
        _syntheticTimeSeconds = accumulatedSeconds;
    }
    av_packet_free(&preroll);
    return YES;
}

- (BOOL)seekToTime:(NSTimeInterval)time error:(NSError **)error {
    if (_vivid) {
        FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
        return [_vivid seek:time error:error];
    }
    if (_customIOContext) {
        if (error) *error = FFmpegError(AVERROR(ESPIPE), @"Live stream does not support seeking");
        return NO;
    }
    if (!_formatContext || _audioStreamIndex < 0 || !isfinite(time)) return NO;
    AVStream *stream = _formatContext->streams[_audioStreamIndex];
    if (!FFmpegFormatRequiresPacketScanSeek(_formatContext->iformat,
                                            stream,
                                            _fileInfo.bitRateKbps,
                                            _containsDTSSync)) {
        int64_t timestamp = av_rescale_q((int64_t)llround(MAX(0, time) * AV_TIME_BASE),
                                        AV_TIME_BASE_Q, stream->time_base);
        FFmpegBeginInterruptibleOperation(&_interruptState, _ioTimeoutNanos);
        int result = avformat_seek_file(_formatContext, (int)_audioStreamIndex,
                                        INT64_MIN, timestamp, timestamp,
                                        AVSEEK_FLAG_BACKWARD);
        if (result >= 0) {
            avcodec_flush_buffers(_codecContext);
            if (_resampler) swr_close(_resampler);
            if (_resampler) swr_init(_resampler);
            _inputEnded = NO;
            _flushSent = NO;
            _decoderEnded = NO;
            _pendingSeekResult = nil;
            if (_packetPending) av_packet_unref(_packet);
            _packetPending = NO;
            _usesSyntheticTimestamps = NO;
            _syntheticTimeSeconds = MAX(0.0, time);
            return YES;
        }
    }
    return [self seekByScanningPacketsToTime:time error:error];
}

- (void)cancel {
    atomic_store_explicit(&_interruptState.cancelled, true, memory_order_release);
}

- (void)closeDecoder {
    _vivid = nil;
    _pendingSeekResult = nil;
    swr_free(&_resampler);
    av_channel_layout_uninit(&_resamplerInputLayout);
    av_frame_free(&_frame);
    av_packet_free(&_packet);
    avcodec_free_context(&_codecContext);
    avformat_close_input(&_formatContext);
    if (_customIOContext) {
        av_freep(&_customIOContext->buffer);
        avio_context_free(&_customIOContext);
    }
    _streamReadBlock = nil;
    _streamReadError = nil;
}

@end

#pragma mark - Embedded karaoke tracks

enum { KaraokeSampleRate = 48000, KaraokeChannels = 2, KaraokeBytesPerFrame = sizeof(float) * KaraokeChannels };

typedef struct {
    AVCodecContext *codec;
    SwrContext *swr;
    AVChannelLayout layout;
    int inputRate;
    enum AVSampleFormat inputFormat;
    AVRational timeBase;
    int64_t nextFrame;
    BOOL positioned;
    BOOL decoded;
} KaraokeTrack;

typedef struct {
    AudioFileID file;
    int64_t origin;
    int64_t declaredLength;
    int64_t written;
    BOOL silent;
    float *pcm;
    unsigned int capacity;
    OSStatus fileError;
} KaraokeMix;

static int64_t KaraokeRescale(int64_t value, AVRational timeBase) {
    return av_rescale_q(value, timeBase, (AVRational){1, KaraokeSampleRate});
}

static int KaraokeWrite(KaraokeMix *mix, KaraokeTrack *track, int count) {
    if (count <= 0) return 0;
    // A decoded timestamp cannot exceed the signed byte offsets understood by AudioFile.
    const int64_t limit = INT64_MAX / KaraokeBytesPerFrame;
    if (track->nextFrame < -limit || track->nextFrame > limit - count) return AVERROR_INVALIDDATA;
    int64_t position = track->nextFrame;
    track->nextFrame += count;
    if (mix->silent) return 0;
    float *pcm = mix->pcm;
    if (position < 0) {
        int trim = (int)MIN(-position, count);
        count -= trim;
        position += trim;
        pcm += trim * KaraokeChannels;
    }
    if (mix->declaredLength > 0) count = (int)MIN((int64_t)count, MAX(0, mix->declaredLength - position));
    float existing[4096 * KaraokeChannels];
    while (count > 0) {
        int frames = MIN(count, 4096);
        int overlap = (int)MIN((int64_t)frames, MAX(0, mix->written - position));
        if (overlap > 0) {
            UInt32 bytes = (UInt32)(overlap * KaraokeBytesPerFrame);
            mix->fileError = AudioFileReadBytes(mix->file, false, position * KaraokeBytesPerFrame, &bytes, existing);
            if (mix->fileError || bytes != overlap * KaraokeBytesPerFrame) return AVERROR(EIO);
            for (int i = 0; i < overlap * KaraokeChannels; ++i) pcm[i] += existing[i];
        }
        UInt32 bytes = (UInt32)(frames * KaraokeBytesPerFrame);
        mix->fileError = AudioFileWriteBytes(mix->file, false, position * KaraokeBytesPerFrame, &bytes, pcm);
        if (mix->fileError || bytes != frames * KaraokeBytesPerFrame) return AVERROR(EIO);
        pcm += frames * KaraokeChannels;
        position += frames;
        mix->written = MAX(mix->written, position);
        count -= frames;
    }
    return 0;
}

static int KaraokeConvert(KaraokeTrack *track, KaraokeMix *mix, const uint8_t **input, int samples) {
    // A codec frame is converted in one call so its PTS remains associated with precisely these samples.
    int bound = swr_get_out_samples(track->swr, samples);
    if (bound < 0) return bound;
    if (bound > 2 * 1024 * 1024) return AVERROR_INVALIDDATA;
    bound = MAX(bound, 32);
    av_fast_malloc(&mix->pcm, &mix->capacity, (size_t)bound * KaraokeBytesPerFrame);
    if (!mix->pcm) return AVERROR(ENOMEM);
    uint8_t *output = (uint8_t *)mix->pcm;
    int converted = swr_convert(track->swr, &output, bound, input, samples);
    if (converted <= 0) return converted;
    int rc = KaraokeWrite(mix, track, converted);
    return rc < 0 ? rc : converted;
}

static int KaraokeDrainResampler(KaraokeTrack *track, KaraokeMix *mix) {
    if (!track->swr) return 0;
    int rc;
    do { rc = KaraokeConvert(track, mix, NULL, 0); } while (rc > 0);
    return rc;
}

static int KaraokeFrame(KaraokeTrack *track, KaraokeMix *mix, AVFrame *frame) {
    int rate = frame->sample_rate > 0 ? frame->sample_rate : track->codec->sample_rate;
    if (rate <= 0 || frame->nb_samples <= 0) return AVERROR_INVALIDDATA;
    track->decoded = YES;
    AVChannelLayout layout = frame->ch_layout;
    if (layout.nb_channels <= 0 || layout.order == AV_CHANNEL_ORDER_UNSPEC) {
        int channels = layout.nb_channels > 0 ? layout.nb_channels : track->codec->ch_layout.nb_channels;
        if (channels <= 0) return AVERROR_INVALIDDATA;
        av_channel_layout_default(&layout, channels);
    }
    int64_t timestamp = frame->best_effort_timestamp;
    if (timestamp == AV_NOPTS_VALUE) timestamp = frame->pts;
    BOOL hasTime = timestamp != AV_NOPTS_VALUE;
    int64_t start = hasTime ? KaraokeRescale(timestamp, track->timeBase) : 0;
    const int64_t limit = INT64_MAX / KaraokeBytesPerFrame;
    if (hasTime && (start < -limit || start > limit)) return AVERROR_INVALIDDATA;
    start -= mix->origin;
    int64_t delay = track->swr ? swr_get_delay(track->swr, KaraokeSampleRate) : 0;
    // Matroska commonly rounds packet timestamps to milliseconds. Preserve continuous PCM at that precision.
    int64_t timeResolution = MAX(2, av_rescale_q_rnd(1, track->timeBase, (AVRational){1, KaraokeSampleRate}, AV_ROUND_UP) + 1);
    BOOL gap = hasTime && track->positioned && llabs(start - delay - track->nextFrame) > timeResolution;
    BOOL changed = !track->swr || track->inputRate != rate || track->inputFormat != frame->format ||
        av_channel_layout_compare(&track->layout, &layout) != 0;
    if (changed || gap) {
        int rc = KaraokeDrainResampler(track, mix);
        if (rc < 0) return rc;
        swr_free(&track->swr);
        av_channel_layout_uninit(&track->layout);
        AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
        rc = swr_alloc_set_opts2(&track->swr, &stereo, AV_SAMPLE_FMT_FLT, KaraokeSampleRate,
                                 &layout, (enum AVSampleFormat)frame->format, rate, 0, NULL);
        if (rc < 0 || (rc = swr_init(track->swr)) < 0 || (rc = av_channel_layout_copy(&track->layout, &layout)) < 0) return rc;
        track->inputRate = rate;
        track->inputFormat = (enum AVSampleFormat)frame->format;
    }
    if ((!track->positioned || gap) && hasTime) track->nextFrame = start;
    track->positioned = YES;
    return KaraokeConvert(track, mix, (const uint8_t **)frame->extended_data, frame->nb_samples);
}

static int KaraokeReceive(KaraokeTrack *track, KaraokeMix *mix, AVFrame *frame, FFmpegInterruptState *interrupt) {
    int rc;
    while ((rc = avcodec_receive_frame(track->codec, frame)) == 0) {
        if (FFmpegInterruptCallback(interrupt)) { av_frame_unref(frame); return AVERROR_EXIT; }
        rc = KaraokeFrame(track, mix, frame);
        av_frame_unref(frame);
        if (rc < 0) return rc;
    }
    return rc == AVERROR(EAGAIN) || rc == AVERROR_EOF ? 0 : rc;
}

static int KaraokePacket(KaraokeTrack *track, KaraokeMix *mix, AVFrame *frame, AVPacket *packet, FFmpegInterruptState *interrupt) {
    int rc = avcodec_send_packet(track->codec, packet);
    if (rc == AVERROR(EAGAIN)) {
        rc = KaraokeReceive(track, mix, frame, interrupt);
        if (rc < 0) return rc;
        rc = avcodec_send_packet(track->codec, packet);
    }
    if (rc < 0 && rc != AVERROR_EOF) return rc;
    return KaraokeReceive(track, mix, frame, interrupt);
}

@implementation FFmpegKaraokeRenderJob {
    FFmpegInterruptState _interrupt;
}

- (instancetype)init {
    if ((self = [super init])) {
        atomic_init(&_interrupt.cancelled, false);
        atomic_init(&_interrupt.timedOut, false);
        atomic_init(&_interrupt.deadlineNanos, 0);
    }
    return self;
}

- (void)cancel { atomic_store_explicit(&_interrupt.cancelled, true, memory_order_release); }

- (BOOL)renderSource:(NSURL *)source audioOrdinals:(NSArray<NSNumber *> *)ordinals to:(NSURL *)destination error:(NSError **)error {
    AVFormatContext *context = avformat_alloc_context();
    AVDictionary *options = NULL;
    AVPacket *packet = NULL;
    AVFrame *frame = NULL;
    KaraokeTrack *tracks = NULL;
    KaraokeMix mix = { .silent = ordinals.count == 0 };
    int rc = AVERROR(ENOMEM);
    unsigned int streamCount = 0;
    if (!context) goto finish;
    context->interrupt_callback = (AVIOInterruptCB){ FFmpegInterruptCallback, &_interrupt };
    if (!source.isFileURL || !destination.isFileURL) { rc = AVERROR(EINVAL); goto finish; }
    rc = av_dict_set(&options, "protocol_whitelist", "file", 0);
    if (rc < 0) goto finish;
    rc = avformat_open_input(&context, source.fileSystemRepresentation, NULL, &options);
    if (rc < 0) goto finish;
    rc = avformat_find_stream_info(context, NULL);
    if (rc < 0) goto finish;
    streamCount = context->nb_streams;
    tracks = av_calloc(streamCount, sizeof(*tracks));
    if (!tracks) { rc = AVERROR(ENOMEM); goto finish; }
    // Movie edit lists and Matroska blocks use the container's zero. The first packet can follow real silence.
    BOOL movie = av_match_name("mov", context->iformat->name);
    BOOL matroska = av_match_name("matroska", context->iformat->name);
    if (!movie && !matroska && context->start_time != AV_NOPTS_VALUE) {
        mix.origin = KaraokeRescale(context->start_time, AV_TIME_BASE_Q);
    }
    if (mix.origin < -INT64_MAX / (KaraokeBytesPerFrame * 2) || mix.origin > INT64_MAX / (KaraokeBytesPerFrame * 2)) {
        rc = AVERROR_INVALIDDATA; goto finish;
    }
    if (context->duration > 0) mix.declaredLength = KaraokeRescale(context->duration, AV_TIME_BASE_Q);
    if (mix.declaredLength < 0 || mix.declaredLength > INT64_MAX / KaraokeBytesPerFrame) { rc = AVERROR_INVALIDDATA; goto finish; }

    {
        NSSet<NSNumber *> *selected = [NSSet setWithArray:ordinals];
        const AVCodec *bestDecoder = NULL;
        int best = mix.silent ? av_find_best_stream(context, AVMEDIA_TYPE_AUDIO, -1, -1, &bestDecoder, 0) : -1;
        if (mix.silent && best < 0) { rc = best; goto finish; }
        NSInteger ordinal = 0;
        NSUInteger opened = 0;
        for (unsigned int i = 0; i < streamCount; ++i) {
            AVStream *stream = context->streams[i];
            // With a leading empty edit on every track, libavformat reports the movie's end minus its start.
            if (movie && context->duration > 0 && stream->start_time > 0 && stream->duration > 0 &&
                stream->start_time <= INT64_MAX - stream->duration) {
                int64_t end = KaraokeRescale(stream->start_time + stream->duration, stream->time_base);
                if (end < 0 || end > INT64_MAX / KaraokeBytesPerFrame) { rc = AVERROR_INVALIDDATA; goto finish; }
                mix.declaredLength = MAX(mix.declaredLength, end);
            }
            if (stream->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) { stream->discard = AVDISCARD_ALL; continue; }
            BOOL wanted = mix.silent ? (int)i == best : [selected containsObject:@(ordinal)];
            ++ordinal;
            if (!wanted) {
                // With no declared duration the last audio packet on any track gives us the song end.
                if (mix.declaredLength > 0) stream->discard = AVDISCARD_ALL;
                continue;
            }
            const AVCodec *decoder = avcodec_find_decoder(stream->codecpar->codec_id);
            if (!decoder) { rc = AVERROR_DECODER_NOT_FOUND; goto finish; }
            KaraokeTrack *track = &tracks[i];
            track->codec = avcodec_alloc_context3(decoder);
            if (!track->codec) { rc = AVERROR(ENOMEM); goto finish; }
            rc = avcodec_parameters_to_context(track->codec, stream->codecpar);
            if (rc < 0) goto finish;
            track->timeBase = stream->time_base;
            track->codec->pkt_timebase = stream->time_base;
            rc = avcodec_open2(track->codec, decoder, NULL);
            if (rc < 0) goto finish;
            if (stream->start_time != AV_NOPTS_VALUE) {
                int64_t start = KaraokeRescale(stream->start_time, stream->time_base);
                if (start < -INT64_MAX / KaraokeBytesPerFrame || start > INT64_MAX / KaraokeBytesPerFrame) { rc = AVERROR_INVALIDDATA; goto finish; }
                track->nextFrame = start - mix.origin;
            }
            ++opened;
        }
        if (opened == 0 || (!mix.silent && opened != selected.count)) { rc = AVERROR_STREAM_NOT_FOUND; goto finish; }
    }

    {
        AudioStreamBasicDescription description = { .mSampleRate = KaraokeSampleRate, .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagsNativeFloatPacked, .mBytesPerPacket = KaraokeBytesPerFrame,
            .mFramesPerPacket = 1, .mBytesPerFrame = KaraokeBytesPerFrame, .mChannelsPerFrame = KaraokeChannels, .mBitsPerChannel = 32 };
        mix.fileError = AudioFileCreateWithURL((__bridge CFURLRef)destination, kAudioFileCAFType, &description, 0, &mix.file);
        if (mix.fileError) { rc = AVERROR(EIO); goto finish; }
    }
    packet = av_packet_alloc();
    frame = av_frame_alloc();
    if (!packet || !frame) { rc = AVERROR(ENOMEM); goto finish; }
    {
        int64_t packetEnd = 0;
        BOOL verifiedSilence = NO;
        while ((rc = av_read_frame(context, packet)) >= 0) {
            if (FFmpegInterruptCallback(&_interrupt)) { rc = AVERROR_EXIT; break; }
            int i = packet->stream_index;
            if (i >= 0 && (unsigned int)i < streamCount && context->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
                if (mix.declaredLength == 0 && packet->pts != AV_NOPTS_VALUE && packet->duration >= 0 &&
                    packet->pts <= INT64_MAX - packet->duration) {
                    int64_t end = KaraokeRescale(packet->pts + packet->duration, context->streams[i]->time_base);
                    if (end >= 0 && end <= INT64_MAX / KaraokeBytesPerFrame) packetEnd = MAX(packetEnd, end - mix.origin);
                }
                if (tracks[i].codec) {
                    rc = KaraokePacket(&tracks[i], &mix, frame, packet, &_interrupt);
                    if (rc < 0) break;
                    verifiedSilence = mix.silent && mix.declaredLength > 0 && tracks[i].decoded;
                }
            }
            av_packet_unref(packet);
            if (verifiedSilence) break;
        }
        if (rc < 0 && rc != AVERROR_EOF) goto finish;
        for (unsigned int i = 0; i < streamCount; ++i) {
            if (!tracks[i].codec) continue;
            if (!verifiedSilence) {
                rc = KaraokePacket(&tracks[i], &mix, frame, NULL, &_interrupt);
                if (rc < 0) goto finish;
                rc = KaraokeDrainResampler(&tracks[i], &mix);
                if (rc < 0) goto finish;
            }
            if (!tracks[i].decoded) { rc = AVERROR_INVALIDDATA; goto finish; }
            packetEnd = MAX(packetEnd, tracks[i].nextFrame);
        }
        int64_t end = mix.declaredLength > 0 ? mix.declaredLength : MAX(mix.written, packetEnd);
        if (end <= 0 || end > INT64_MAX / KaraokeBytesPerFrame) { rc = AVERROR_INVALIDDATA; goto finish; }
        if (end > mix.written) {
            // A distant write creates a sparse zero-filled gap, including the entirely muted case.
            float silence[KaraokeChannels] = { 0 };
            UInt32 bytes = sizeof(silence);
            mix.fileError = AudioFileWriteBytes(mix.file, false, (end - 1) * KaraokeBytesPerFrame, &bytes, silence);
            if (mix.fileError || bytes != sizeof(silence)) { rc = AVERROR(EIO); goto finish; }
        }
        rc = FFmpegInterruptCallback(&_interrupt) ? AVERROR_EXIT : 0;
    }

finish:
    av_dict_free(&options);
    av_packet_free(&packet);
    av_frame_free(&frame);
    if (tracks) for (unsigned int i = 0; i < streamCount; ++i) {
        avcodec_free_context(&tracks[i].codec);
        swr_free(&tracks[i].swr);
        av_channel_layout_uninit(&tracks[i].layout);
    }
    av_free(tracks);
    av_free(mix.pcm);
    avformat_close_input(&context);
    if (mix.file) {
        OSStatus close = AudioFileClose(mix.file);
        if (close && !mix.fileError) mix.fileError = close;
    }
    if (rc < 0 || mix.fileError) {
        if (error) *error = mix.fileError ? [NSError errorWithDomain:NSOSStatusErrorDomain code:mix.fileError userInfo:nil]
                                          : FFmpegOperationError(rc, @"Rendering embedded audio tracks", &_interrupt);
        return NO;
    }
    return YES;
}
@end
