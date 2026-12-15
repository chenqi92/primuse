#import "AV3AAudioReader.h"
#import "AV3ARenderer.h"
#include <math.h>

static const int kBlock = 1024;

static NSError *AV3AError(int code, NSString *reason) {
    return [NSError errorWithDomain:@"com.welape.yuanyin.av3a" code:code
                           userInfo:@{NSLocalizedDescriptionKey:reason}];
}

static NSString *AV3AScene(VEAV3AFrameInfo info) {
    if (info.hoa_order) return [NSString stringWithFormat:@"HOA-%d", info.hoa_order];
    NSString *bed = nil;
    switch (info.channel_number_index) {
        case 0: bed = @"1.0"; break;
        case 1: bed = @"2.0"; break;
        case 2: bed = @"5.1"; break;
        case 3: bed = @"7.1"; break;
        case 7: bed = @"5.1.2"; break;
        case 8: bed = @"5.1.4"; break;
        case 9: bed = @"7.1.2"; break;
        case 10: bed = @"7.1.4"; break;
        default: break;
    }
    if (!info.object_count) return bed ?: [NSString stringWithFormat:@"%dch",info.channel_count];
    NSString *objects = [NSString stringWithFormat:@"%d OBJ", info.object_count];
    return bed ? [NSString stringWithFormat:@"%@ + %@",bed,objects] : objects;
}

@implementation AV3AAudioReader {
    AVFormatContext *_context;
    AVIOContext *_raw;
    AVIOInterruptCB _interrupt;
    AVPacket *_packet;
    int _stream;
    int64_t _next, _total, _target;
    VEAV3AFrameInfo _info;
    VEAV3AHandle *_decoder;
    AV3ARenderer _renderer;
    AVAudioFormat *_output;
    int _errors;
    BOOL _logged;
}

- (void)dealloc {
    if (_raw) avio_closep(&_raw);
    av_packet_free(&_packet);
    ve_av3a_decoder_free(_decoder);
}

- (BOOL)configure {
    _decoder = ve_av3a_decoder_new(NULL, 0);
    if (!_decoder || _info.sample_rate <= 0 || _total <= 0) return NO;
    _fileInfo = [FFmpegAudioFileInfo new];
    _fileInfo.codecName = @"av3a";
    _fileInfo.formatName = _raw ? @"aatf" : @"mp4";
    _fileInfo.channelCount = _info.channel_count;
    _fileInfo.sampleRate = _info.sample_rate;
    _fileInfo.bitDepth = _info.bit_depth;
    _fileInfo.bitRateKbps = _info.bitrate_kbps;
    _fileInfo.duration = (double)_total * kBlock / _info.sample_rate;
    _fileInfo.spatialLayout = AV3AScene(_info);
    return YES;
}

- (instancetype)initWithRawURL:(NSURL *)url interrupt:(AVIOInterruptCB)interrupt {
    if (!(self = [super init])) return nil;
    _interrupt = interrupt;
    if (avio_open2(&_raw, url.fileSystemRepresentation, AVIO_FLAG_READ, &_interrupt, NULL) < 0) return nil;
    uint8_t header[9];
    if (avio_read(_raw, header, sizeof(header)) != sizeof(header) ||
        !ve_av3a_probe_aatf(header, sizeof(header), &_info) || !_info.frame_bytes ||
        avio_seek(_raw, 0, SEEK_SET) < 0) return nil;
    int64_t length = avio_size(_raw);
    if (length < (int64_t)_info.frame_bytes) return nil;
    _total = length / (int64_t)_info.frame_bytes;
    _packet = av_packet_alloc();
    if (!_packet || ![self configure]) return nil;
    return self;
}

- (int)loadPacket {
    if (_interrupt.callback && _interrupt.callback(_interrupt.opaque)) return AVERROR_EXIT;
    if (_packet->size > 0) return 0;
    if (_raw) {
        if (_next >= _total) return AVERROR_EOF;
        int rc = av_get_packet(_raw, _packet, (int)_info.frame_bytes);
        return rc < 0 ? rc : 0;
    }
    for (;;) {
        int rc = av_read_frame(_context, _packet);
        if (rc < 0) return rc;
        if (_packet->stream_index == _stream) return 0;
        av_packet_unref(_packet);
    }
}

- (instancetype)initWithContainer:(AVFormatContext *)context stream:(int)index {
    if (!(self = [super init])) return nil;
    _context = context;
    _interrupt = context->interrupt_callback;
    _stream = index;
    _packet = av_packet_alloc();
    if (!_packet || [self loadPacket] < 0 || _packet->size <= 0 ||
        !ve_av3a_probe_aatf(_packet->data, _packet->size, &_info) ||
        _info.frame_bytes != (size_t)_packet->size) return nil;
    AVStream *stream = context->streams[index];
    _total = stream->nb_frames;
    if (_total <= 0 && stream->duration > 0)
        _total = av_rescale_q(stream->duration, stream->time_base, (AVRational){kBlock, _info.sample_rate});
    if (_total <= 0 && context->duration > 0)
        _total = av_rescale_q(context->duration, AV_TIME_BASE_Q, (AVRational){kBlock, _info.sample_rate});
    if (![self configure]) return nil;
    return self;
}

- (void)prepareOutput {
    BOOL spatial = _info.channel_count > 2 || _info.object_count > 0;
    int count = 2;
    if (!_headphones && spatial && _maximumChannels >= 6)
        count = _maximumChannels >= 8 && (_info.channel_count > 6 || _info.object_count) ? 8 : 6;
    _headphones = _headphones && spatial && !_info.hoa_order;
    AudioChannelLayoutTag tag = count == 8 ? kAudioChannelLayoutTag_WAVE_7_1
        : count == 6 ? kAudioChannelLayoutTag_MPEG_5_1_A : kAudioChannelLayoutTag_Stereo;
    AVAudioChannelLayout *layout = [[AVAudioChannelLayout alloc] initWithLayoutTag:tag];
    _output = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:_info.sample_rate channelLayout:layout];
    _fileInfo.outputLayout = count == 8 ? @"PCM 7.1" : count == 6 ? @"PCM 5.1"
        : _headphones ? @"Binaural 2.0" : @"PCM 2.0";
}

- (FFmpegAudioReadResult *)read:(NSError **)error {
    if (!_output) [self prepareOutput];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_output frameCapacity:kBlock];
    if (!buffer.floatChannelData) {
        if (error) *error = AV3AError(AVERROR(ENOMEM), @"AV3A PCM allocation failed");
        return nil;
    }
    buffer.frameLength = kBlock;
    for (;;) {
        int status = [self loadPacket];
        if (status < 0) {
            if (status == AVERROR_EOF) return [FFmpegAudioReadResult new];
            if (error) *error = AV3AError(status, @"AV3A packet read failed");
            return nil;
        }
        VEAV3ADecodedFrame frame = {0};
        VEAV3AFrameInfo h;
        BOOL valid = _packet->size > 0 && ve_av3a_probe_aatf(_packet->data, _packet->size, &h)
            && h.frame_bytes == (size_t)_packet->size && h.sample_rate == _info.sample_rate
            && h.channel_number_index == _info.channel_number_index && h.object_count == _info.object_count
            && h.hoa_order == _info.hoa_order && h.channel_count == _info.channel_count
            && ve_av3a_decoder_push(_decoder, _packet->data, _packet->size) == 0
            && ve_av3a_decoder_pop(_decoder, &frame) == 1 && frame.frame_count == kBlock;
        av_packet_unref(_packet);
        int64_t index = _next++;
        if (valid) {
            valid = AV3ARender(&_renderer, &frame, (int)_output.channelCount, _headphones, buffer.floatChannelData);
            if (!_logged) {
                NSLog(@"AV3A %s %@ → %@, static=%d dynamic=%d", ve_av3a_library_version(),
                      _fileInfo.spatialLayout, _fileInfo.outputLayout, frame.has_static_metadata, frame.has_dynamic_metadata);
                _logged = YES;
            }
            ve_av3a_frame_release(&frame);
        }
        if (valid) _errors = 0;
        else {
            // Keep the timeline (and LRC sync) across an isolated bad block.
            memset(&_renderer, 0, sizeof(_renderer));
            if (++_errors == 1) NSLog(@"AV3A invalid header, CRC or payload at block %lld; muted", index);
            if (_errors >= 8) {
                if (error) *error = AV3AError(AVERROR_INVALIDDATA, @"AV3A repeated invalid frames");
                return nil;
            }
            for (unsigned c = 0; c < _output.channelCount; ++c)
                memset(buffer.floatChannelData[c], 0, kBlock * sizeof(float));
        }
        if (index < _target) continue;
        FFmpegAudioReadResult *result = [FFmpegAudioReadResult new];
        result.buffer = buffer;
        result.presentationTime = (double)index * kBlock / _info.sample_rate;
        result.hasPresentationTime = YES;
        return result;
    }
}

- (BOOL)positionAtBlock:(int64_t)block {
    av_packet_unref(_packet);
    if (_raw) {
        if (avio_seek(_raw, block * (int64_t)_info.frame_bytes, SEEK_SET) < 0) return NO;
        _next = block;
        return YES;
    }
    AVStream *stream = _context->streams[_stream];
    int64_t start = stream->start_time == AV_NOPTS_VALUE ? 0 : stream->start_time;
    AVRational period = {kBlock, _info.sample_rate};
    int64_t pts = start + av_rescale_q(block, period, stream->time_base);
    if (av_seek_frame(_context, _stream, pts, AVSEEK_FLAG_BACKWARD) < 0 || [self loadPacket] < 0) return NO;
    _next = _packet->pts == AV_NOPTS_VALUE ? block :
        av_rescale_q(_packet->pts - start, stream->time_base, period);
    return _next >= 0 && _next <= block;
}

- (BOOL)seek:(NSTimeInterval)time error:(NSError **)error {
    if (!isfinite(time)) return NO;
    _target = (int64_t)floor(fmax(0, fmin(time, _fileInfo.duration)) * _info.sample_rate / kBlock);
    // Rebuild overlap and interpolation history. Search for the last static
    // scene in growing windows; encoders need not repeat it at a fixed rate.
    int64_t last = MAX(0, _target - 2);
    int64_t resume = last;
    if (_info.object_count || _info.hoa_order) {
        int64_t window = 64;
        do {
            int64_t first = MAX(0, last - window + 1);
            if (![self positionAtBlock:first]) goto failed;
            resume = -1;
            while (_next <= last) {
                if ([self loadPacket] < 0) goto failed;
                if (_packet->size > 0 && ve_av3a_static_anchor(_packet->data, _packet->size))
                    resume = _next;
                av_packet_unref(_packet);
                ++_next;
            }
            if (resume >= 0) break;
            if (first == 0) { resume = 0; break; }
            last = first - 1;
            window = MIN(window * 2, 4096);
        } while (YES);
    }
    if (![self positionAtBlock:resume]) goto failed;
    ve_av3a_decoder_reset(_decoder);
    memset(&_renderer, 0, sizeof(_renderer));
    _errors = 0;
    return YES;
failed:
    if (error) *error = AV3AError(AVERROR_INVALIDDATA, @"AV3A seek failed");
    return NO;
}
@end
