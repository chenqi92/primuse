#import "AudioPlayerNodeClockReader.h"

BOOL PrimuseSeekAudioFile(AVAudioFile *file, AVAudioFramePosition frame) {
    if (file == nil || frame < 0) return NO;
    @try {
        if (file.framePosition == frame) return YES;
        file.framePosition = frame;
        return file.framePosition == frame;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

AVAudioTime * _Nullable PrimusePlayerTimeForNode(AVAudioPlayerNode *node) {
    @try {
        AVAudioTime *nodeTime = node.lastRenderTime;
        if (nodeTime == nil || !nodeTime.isSampleTimeValid) {
            return nil;
        }

        AVAudioTime *playerTime = [node playerTimeForNodeTime:nodeTime];
        if (playerTime == nil || !playerTime.isSampleTimeValid) {
            return nil;
        }
        return playerTime;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

BOOL PrimusePlayerNodeHasRenderTime(AVAudioPlayerNode *node) {
    @try {
        return node.lastRenderTime != nil;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

BOOL PrimuseStartPlayerNode(AVAudioPlayerNode *node) {
    @try {
#ifdef __IPHONE_27_0  // only the 27 SDKs declare -playAndReturnError:
        if (@available(iOS 27.0, macOS 27.0, tvOS 27.0, *)) {
            // The 27 systems report a stopped engine or a disconnected node as
            // an error. A node that was never attached still raises, so the
            // @try stays. After a failed start `isPlaying` can still read YES;
            // only the return value says whether the node started.
            NSError *error = nil;
            if (![node playAndReturnError:&error]) {
                NSLog(@"⚠️ AVAudioPlayerNode play failed: %@", error);
                return NO;
            }
            return node.isPlaying;
        }
#endif
        [node play];
        return node.isPlaying;
    } @catch (NSException *exception) {
        NSLog(@"⚠️ AVAudioPlayerNode play raised %@: %@", exception.name, exception.reason);
        return NO;
    }
}

BOOL PrimuseConnectNodes(
    AVAudioEngine *engine,
    AVAudioNode *source,
    AVAudioNode *destination,
    AVAudioFormat * _Nullable format,
    NSError * _Nullable * _Nullable error
) {
    @try {
#ifdef __IPHONE_27_0  // only the 27 SDKs declare -connect:to:format:error:
        if (@available(iOS 27.0, macOS 27.0, tvOS 27.0, *)) {
            NSError *connectError = nil;
            if (![engine connect:source to:destination format:format error:&connectError]) {
                NSLog(@"⚠️ AVAudioEngine connect failed: %@", connectError);
                if (error != NULL) {
                    *error = connectError ?: [NSError errorWithDomain:@"PrimuseAudioEngine"
                                                                 code:1
                                                             userInfo:nil];
                }
                return NO;
            }
            return YES;
        }
#endif
        [engine connect:source to:destination format:format];
        return YES;
    } @catch (NSException *exception) {
        NSLog(@"⚠️ AVAudioEngine connect raised %@: %@", exception.name, exception.reason);
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"PrimuseAudioEngine"
                                         code:1
                                     userInfo:@{
                NSLocalizedDescriptionKey: exception.reason ?: exception.name,
            }];
        }
        return NO;
    }
}

static BOOL PrimuseReportConnectException(NSException *exception, NSError * _Nullable * _Nullable error) {
    NSLog(@"⚠️ AVAudioEngine connect raised %@: %@", exception.name, exception.reason);
    if (error != NULL) {
        *error = [NSError errorWithDomain:@"PrimuseAudioEngine"
                                     code:1
                                 userInfo:@{
            NSLocalizedDescriptionKey: exception.reason ?: exception.name,
        }];
    }
    return NO;
}

static BOOL PrimuseReportConnectError(NSError * _Nullable connectError, NSError * _Nullable * _Nullable error) {
    NSLog(@"⚠️ AVAudioEngine connect failed: %@", connectError);
    if (error != NULL) {
        *error = connectError ?: [NSError errorWithDomain:@"PrimuseAudioEngine" code:1 userInfo:nil];
    }
    return NO;
}

BOOL PrimuseConnectNodeBuses(
    AVAudioEngine *engine,
    AVAudioNode *source,
    NSInteger sourceBus,
    AVAudioNode *destination,
    NSInteger destinationBus,
    AVAudioFormat * _Nullable format,
    NSError * _Nullable * _Nullable error
) {
    @try {
#ifdef __IPHONE_27_0  // only the 27 SDKs declare -connect:to:fromBus:toBus:format:error:
        if (@available(iOS 27.0, macOS 27.0, tvOS 27.0, *)) {
            NSError *connectError = nil;
            if (![engine connect:source to:destination fromBus:(AVAudioNodeBus)sourceBus toBus:(AVAudioNodeBus)destinationBus format:format error:&connectError]) {
                return PrimuseReportConnectError(connectError, error);
            }
            return YES;
        }
#endif
        [engine connect:source to:destination fromBus:(AVAudioNodeBus)sourceBus toBus:(AVAudioNodeBus)destinationBus format:format];
        return YES;
    } @catch (NSException *exception) {
        return PrimuseReportConnectException(exception, error);
    }
}

BOOL PrimuseConnectNodeToPoints(
    AVAudioEngine *engine,
    AVAudioNode *source,
    NSArray<AVAudioConnectionPoint *> *destinations,
    AVAudioFormat * _Nullable format,
    NSError * _Nullable * _Nullable error
) {
    @try {
#ifdef __IPHONE_27_0  // only the 27 SDKs declare -connect:toConnectionPoints:fromBus:format:error:
        if (@available(iOS 27.0, macOS 27.0, tvOS 27.0, *)) {
            NSError *connectError = nil;
            if (![engine connect:source toConnectionPoints:destinations fromBus:0 format:format error:&connectError]) {
                return PrimuseReportConnectError(connectError, error);
            }
            return YES;
        }
#endif
        [engine connect:source toConnectionPoints:destinations fromBus:0 format:format];
        return YES;
    } @catch (NSException *exception) {
        return PrimuseReportConnectException(exception, error);
    }
}

BOOL PrimuseInstallNodeTap(
    AVAudioNode *node,
    NSInteger bus,
    AVAudioFrameCount bufferSize,
    AVAudioFormat * _Nullable format,
    AVAudioNodeTapBlock tapBlock,
    NSError * _Nullable * _Nullable error
) {
    @try {
        if (node.engine == nil) {
            if (error != NULL) {
                *error = [NSError errorWithDomain:@"PrimuseAudioEngine"
                                             code:2
                                         userInfo:@{
                    NSLocalizedDescriptionKey: @"AVAudioNode is not attached to an engine",
                }];
            }
            return NO;
        }
        [node installTapOnBus:(AVAudioNodeBus)bus
                   bufferSize:bufferSize
                       format:format
                        block:tapBlock];
        return YES;
    } @catch (NSException *exception) {
        NSLog(@"⚠️ AVAudioNode installTapOnBus raised %@: %@", exception.name, exception.reason);
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"PrimuseAudioEngine"
                                         code:2
                                     userInfo:@{
                NSLocalizedDescriptionKey: exception.reason ?: exception.name,
            }];
        }
        return NO;
    }
}

BOOL PrimuseRemoveNodeTap(
    AVAudioNode *node,
    NSInteger bus
) {
    @try {
        if (node.engine == nil) {
            return NO;
        }
        [node removeTapOnBus:(AVAudioNodeBus)bus];
        return YES;
    } @catch (NSException *exception) {
        NSLog(@"⚠️ AVAudioNode removeTapOnBus raised %@: %@", exception.name, exception.reason);
        return NO;
    }
}

BOOL PrimuseSampleBufferAttachRenderer(
    AVSampleBufferRenderSynchronizer *synchronizer,
    AVSampleBufferAudioRenderer *renderer
) {
    @try {
        [synchronizer addRenderer:renderer];
        return YES;
    } @catch (NSException *exception) {
        NSLog(@"⚠️ AVSampleBufferRenderSynchronizer addRenderer raised %@: %@", exception.name, exception.reason);
        return NO;
    }
}

void PrimuseSampleBufferDetachRenderer(
    AVSampleBufferRenderSynchronizer *synchronizer,
    AVSampleBufferAudioRenderer *renderer
) {
    @try {
        [synchronizer removeRenderer:renderer atTime:kCMTimeInvalid completionHandler:nil];
    } @catch (NSException *exception) {
        NSLog(@"⚠️ AVSampleBufferRenderSynchronizer removeRenderer raised %@: %@", exception.name, exception.reason);
    }
}

BOOL PrimuseSampleBufferEnqueue(
    AVSampleBufferAudioRenderer *renderer,
    CMSampleBufferRef sampleBuffer,
    NSError * _Nullable * _Nullable error
) {
    @try {
        if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            if (error != NULL) {
                *error = renderer.error ?: [NSError errorWithDomain:@"PrimuseSampleBufferRenderer"
                                                               code:1
                                                           userInfo:nil];
            }
            return NO;
        }
        [renderer enqueueSampleBuffer:sampleBuffer];
        if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            if (error != NULL) {
                *error = renderer.error ?: [NSError errorWithDomain:@"PrimuseSampleBufferRenderer"
                                                               code:1
                                                           userInfo:nil];
            }
            return NO;
        }
        return YES;
    } @catch (NSException *exception) {
        NSLog(@"⚠️ AVSampleBufferAudioRenderer enqueueSampleBuffer raised %@: %@", exception.name, exception.reason);
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"PrimuseSampleBufferRenderer"
                                         code:2
                                     userInfo:@{
                NSLocalizedDescriptionKey: exception.reason ?: exception.name,
            }];
        }
        return NO;
    }
}

void PrimuseSampleBufferFlush(AVSampleBufferAudioRenderer *renderer) {
    @try {
        [renderer flush];
    } @catch (NSException *exception) {
        NSLog(@"⚠️ AVSampleBufferAudioRenderer flush raised %@: %@", exception.name, exception.reason);
    }
}

BOOL PrimuseSampleBufferIsReadyForMoreMediaData(AVSampleBufferAudioRenderer *renderer) {
    @try {
        return renderer.isReadyForMoreMediaData;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

BOOL PrimuseSampleBufferRendererFailed(
    AVSampleBufferAudioRenderer *renderer,
    NSError * _Nullable * _Nullable error
) {
    @try {
        if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            if (error != NULL) {
                *error = renderer.error;
            }
            return YES;
        }
        return NO;
    } @catch (__unused NSException *exception) {
        return YES;
    }
}

void PrimuseSampleBufferRequestMediaDataWhenReady(
    AVSampleBufferAudioRenderer *renderer,
    dispatch_queue_t queue,
    void (^block)(void)
) {
    @try {
        [renderer requestMediaDataWhenReadyOnQueue:queue usingBlock:block];
    } @catch (NSException *exception) {
        NSLog(@"⚠️ AVSampleBufferAudioRenderer requestMediaDataWhenReady raised %@: %@", exception.name, exception.reason);
    }
}

void PrimuseSampleBufferStopRequestingMediaData(AVSampleBufferAudioRenderer *renderer) {
    @try {
        [renderer stopRequestingMediaData];
    } @catch (NSException *exception) {
        NSLog(@"⚠️ AVSampleBufferAudioRenderer stopRequestingMediaData raised %@: %@", exception.name, exception.reason);
    }
}

NSNotificationName PrimuseSampleBufferWasFlushedAutomaticallyNotification(void) {
    return AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification;
}

NSNotificationName PrimuseSampleBufferOutputConfigurationDidChangeNotification(void) {
    return AVSampleBufferAudioRendererOutputConfigurationDidChangeNotification;
}

double PrimuseSampleBufferFlushTimeSeconds(NSNotification *notification) {
    id raw = notification.userInfo[AVSampleBufferAudioRendererFlushTimeKey];
    if (![raw isKindOfClass:[NSValue class]]) {
        return NAN;
    }
    CMTime time = [(NSValue *)raw CMTimeValue];
    if (!CMTIME_IS_NUMERIC(time)) {
        return NAN;
    }
    return CMTimeGetSeconds(time);
}
