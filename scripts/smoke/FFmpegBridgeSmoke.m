#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

#import "../../Primuse/Services/Audio/FFmpegDecoderBridge.h"
#import "../../Primuse/Services/Audio/AV3ARenderer.h"

static BOOL BufferContainsSignal(AVAudioPCMBuffer *buffer) {
    if (!buffer || buffer.frameLength == 0 || !buffer.floatChannelData) return NO;
    const AVAudioFrameCount frames = MIN(buffer.frameLength, 4096);
    for (AVAudioChannelCount channel = 0; channel < buffer.format.channelCount; channel++) {
        const float *samples = buffer.floatChannelData[channel];
        for (AVAudioFrameCount frame = 0; frame < frames; frame++) {
            if (fabsf(samples[frame]) > 0.000001f) return YES;
        }
    }
    return NO;
}

// Sound bed and moving objects share a 10-channel input but must not be
// interpreted as a fixed 5.1.4 speaker layout.
static BOOL CheckAudioVividRenderer(void) {
    float input[64 * 10] = {0}, pcm[8][64] = {0};
    float *planes[8];
    for (int c = 0; c < 8; ++c) planes[c] = pcm[c];
    AV3ARenderer state = {0};
    VEAV3ADecodedFrame frame = {
        .sample_rate = 48000, .frame_count = 64, .channel_count = 10, .bed_channels = 8,
        .object_count = 2, .channel_number_index = 7, .pcm_interleaved = input,
        .objects = {
            {.has_position = true, .azimuth_deg = 45, .distance = 1, .gain = 1},
            {.has_position = true, .cartesian = true, .x = 1, .gain = 1}
        }
    };
    input[0] = input[18] = input[29] = 0.25f;
    if (!AV3ARender(&state, &frame, 2, false, planes) ||
        pcm[0][0] <= 0 || pcm[0][1] <= pcm[1][1] || pcm[1][2] <= pcm[0][2]) return NO;
    frame.objects[0].azimuth_deg = -45;
    frame.objects[1].muted = true;
    input[638] = 0.25f;
    if (!AV3ARender(&state, &frame, 2, false, planes) || pcm[0][1] <= pcm[1][1] ||
        pcm[1][63] <= pcm[0][63] || pcm[0][2] != 0 || pcm[1][2] != 0) return NO;
    input[0] = 0;
    memset(&state, 0, sizeof(state));
    frame.objects[0].jump_position = true;
    frame.objects[0].azimuth_deg = 45;
    if (!AV3ARender(&state, &frame, 2, true, planes) || pcm[0][1] <= 0 || pcm[1][1] != 0 ||
        pcm[1][23] <= 0) return NO;
    frame.objects[0].gain = 0;
    if (!AV3ARender(&state, &frame, 2, true, planes) || pcm[0][1] != 0 || pcm[1][23] != 0) return NO;
    memset(&state, 0, sizeof(state));
    input[34] = input[43] = 0.5f;
    if (!AV3ARender(&state, &frame, 8, false, planes) || pcm[6][3] < 0.49f ||
        pcm[4][3] != 0 || pcm[3][4] != 0.5f) return NO;
    return YES;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "usage: FFmpegBridgeSmoke audio-file [...]\n");
            return 64;
        }

        BOOL allPassed = CheckAudioVividRenderer();
        if (!allPassed) fprintf(stderr, "FAIL Audio Vivid object and bed rendering\n");
        for (int index = 1; index < argc; index++) {
            NSString *path = [NSString stringWithUTF8String:argv[index]];
            NSURL *url = [NSURL fileURLWithPath:path];
            NSError *error = nil;
            FFmpegAudioFileInfo *probe = [FFmpegDecoderBridge probeURL:url error:&error];
            if (!probe) {
                fprintf(stderr, "FAIL probe %s: %s\n", argv[index], error.localizedDescription.UTF8String);
                allPassed = NO;
                continue;
            }
            if (!isfinite(probe.duration) || probe.duration <= 0) {
                fprintf(stderr, "FAIL metadata %s: codec=%s duration=%.6f\n",
                        argv[index], probe.codecName.UTF8String, probe.duration);
                allPassed = NO;
                continue;
            }

            if ([url.pathExtension.lowercaseString isEqualToString:@"wav"]) {
                NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:url error:&error];
                NSData *prefix = [handle readDataUpToLength:256 * 1024 error:&error];
                [handle closeFile];
                BOOL detectedDTS = prefix && [FFmpegDecoderBridge dataContainsDTSSync:prefix];
                BOOL decodedAsDTS = [probe.codecName.lowercaseString containsString:@"dts"];
                if (error || detectedDTS != decodedAsDTS) {
                    fprintf(stderr, "FAIL WAV content routing %s: detectedDTS=%s codec=%s error=%s\n",
                            argv[index], detectedDTS ? "yes" : "no",
                            probe.codecName.UTF8String,
                            error.localizedDescription.UTF8String ?: "none");
                    allPassed = NO;
                    continue;
                }
            }

            FFmpegDecoderBridge *decoder = [[FFmpegDecoderBridge alloc] initWithURL:url error:&error];
            BOOL foundSignal = NO;
            BOOL reachedEnd = NO;
            NSInteger decodedFrames = 0;
            AVAudioChannelCount decodedChannels = 0;
            for (NSInteger attempt = 0; decoder && attempt < 500000; attempt++) {
                FFmpegAudioReadResult *result = [decoder readNextBufferWithError:&error];
                if (!result || !result.buffer) {
                    reachedEnd = result != nil && error == nil;
                    break;
                }
                if (decodedChannels == 0) decodedChannels = result.buffer.format.channelCount;
                decodedFrames += result.buffer.frameLength;
                foundSignal = foundSignal || BufferContainsSignal(result.buffer);
            }

            if (!decoder || error || !reachedEnd || decodedFrames == 0 || !foundSignal) {
                fprintf(stderr, "FAIL decode %s: codec=%s frames=%ld eof=%s error=%s\n",
                        argv[index], probe.codecName.UTF8String, (long)decodedFrames,
                        reachedEnd ? "yes" : "no",
                        error.localizedDescription.UTF8String ?: "none");
                allPassed = NO;
                continue;
            }
            if (probe.channelCount > 2 && decodedChannels != 2) {
                fprintf(stderr, "FAIL downmix %s: sourceChannels=%ld decodedChannels=%u\n",
                        argv[index], (long)probe.channelCount, decodedChannels);
                allPassed = NO;
                continue;
            }

            // Fixtures named `tagged-*` are muxed with a title tag, and
            // `covered-*` also carry an attached picture; the library
            // metadata probe must return both.
            NSString *name = url.lastPathComponent;
            FFmpegAudioFileInfo *metadata = [FFmpegDecoderBridge probeMetadataForURL:url error:&error];
            NSString *title = nil;
            for (NSArray<NSString *> *tag in metadata.tags) {
                if ([tag.firstObject caseInsensitiveCompare:@"title"] == NSOrderedSame) title = tag.lastObject;
            }
            BOOL wantsTitle = [name hasPrefix:@"tagged-"] || [name hasPrefix:@"covered-"];
            BOOL wantsCover = [name hasPrefix:@"covered-"];
            if (!metadata || probe.tags.count != 0 || probe.coverArtData != nil ||
                (wantsTitle && ![title isEqualToString:@"Smoke Title"]) ||
                (wantsCover && metadata.coverArtData.length == 0)) {
                fprintf(stderr, "FAIL container metadata %s: tags=%lu title=%s cover=%lu error=%s\n",
                        argv[index], (unsigned long)metadata.tags.count,
                        title.UTF8String ?: "none",
                        (unsigned long)metadata.coverArtData.length,
                        error.localizedDescription.UTF8String ?: "none");
                allPassed = NO;
                continue;
            }

            printf("PASS %s codec=%s container=%s duration=%.6f sr=%.0f srcCh=%ld outCh=%u depth=%ld frames=%ld tags=%lu cover=%lu\n",
                   url.lastPathComponent.UTF8String,
                   probe.codecName.UTF8String,
                   probe.formatName.UTF8String,
                   probe.duration,
                   probe.sampleRate,
                   (long)probe.channelCount,
                   decodedChannels,
                   (long)probe.bitDepth,
                   (long)decodedFrames,
                   (unsigned long)metadata.tags.count,
                   (unsigned long)metadata.coverArtData.length);
        }
        return allPassed ? 0 : 1;
    }
}
