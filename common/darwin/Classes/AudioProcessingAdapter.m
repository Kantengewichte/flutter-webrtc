#import "AudioProcessingAdapter.h"
#import <WebRTC/RTCAudioRenderer.h>
#import <os/lock.h>
#import <string.h>

@implementation AudioProcessingAdapter {
  NSArray<id<RTCAudioRenderer>>* _renderers;
  NSArray<id<ExternalAudioProcessingDelegate>>* _processors;
  // Reused per-channel rollback storage; grows only when format/frame size changes.
  NSMutableArray<NSMutableData*>* _originalFrameBuffers;
  os_unfair_lock _lock;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _lock = OS_UNFAIR_LOCK_INIT;
    _renderers = @[];
    _processors = @[];
    _originalFrameBuffers = [[NSMutableArray<NSMutableData*> alloc] init];
  }
  return self;
}

- (void)addProcessing:(id<ExternalAudioProcessingDelegate> _Nonnull)processor {
  os_unfair_lock_lock(&_lock);
  if (processor != nil && ![_processors containsObject:processor]) {
    _processors = [_processors arrayByAddingObject:processor];
  }
  os_unfair_lock_unlock(&_lock);
}

- (void)removeProcessing:(id<ExternalAudioProcessingDelegate> _Nonnull)processor {
  os_unfair_lock_lock(&_lock);
  _processors = [_processors filteredArrayUsingPredicate:
      [NSPredicate predicateWithBlock:^BOOL(id evaluatedObject, NSDictionary* bindings) {
        return evaluatedObject != processor;
      }]];
  os_unfair_lock_unlock(&_lock);
}

- (void)addAudioRenderer:(nonnull id<RTCAudioRenderer>)renderer {
  os_unfair_lock_lock(&_lock);
  if (renderer != nil && ![_renderers containsObject:renderer]) {
    _renderers = [_renderers arrayByAddingObject:renderer];
  }
  os_unfair_lock_unlock(&_lock);
}

- (void)removeAudioRenderer:(nonnull id<RTCAudioRenderer>)renderer {
  os_unfair_lock_lock(&_lock);
  _renderers = [_renderers filteredArrayUsingPredicate:
      [NSPredicate predicateWithBlock:^BOOL(id evaluatedObject, NSDictionary* bindings) {
        return evaluatedObject != renderer;
      }]];
  os_unfair_lock_unlock(&_lock);
}

- (NSArray<id<ExternalAudioProcessingDelegate>>*)processorSnapshot {
  os_unfair_lock_lock(&_lock);
  NSArray* snapshot = _processors;
  os_unfair_lock_unlock(&_lock);
  return snapshot;
}

- (void)removeFailedProcessor:(id<ExternalAudioProcessingDelegate>)processor {
  [self removeProcessing:processor];
}

- (void)audioProcessingInitializeWithSampleRate:(size_t)sampleRateHz channels:(size_t)channels {
  // Prepare rollback storage during stream initialization, not the per-frame
  // callback. WebRTC audio frames are 10 ms.
  const NSUInteger frameBytes = (sampleRateHz / 100) * sizeof(float);
  [_originalFrameBuffers removeAllObjects];
  for (NSUInteger channel = 0; channel < channels; channel++) {
    [_originalFrameBuffers addObject:[NSMutableData dataWithLength:frameBytes]];
  }

  for (id<ExternalAudioProcessingDelegate> processor in [self processorSnapshot]) {
    @try {
      [processor audioProcessingInitializeWithSampleRate:sampleRateHz channels:channels];
    } @catch (NSException* exception) {
      NSLog(@"Audio processor initialization failed; removing processor: %@", exception);
      [self removeFailedProcessor:processor];
    }
  }
}

- (AVAudioPCMBuffer*)toPCMBuffer:(RTC_OBJC_TYPE(RTCAudioBuffer) *)audioBuffer {
  AVAudioFormat* format =
      [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                       sampleRate:audioBuffer.frames * 100.0
                                         channels:(AVAudioChannelCount)audioBuffer.channels
                                      interleaved:NO];
  AVAudioPCMBuffer* pcmBuffer =
      [[AVAudioPCMBuffer alloc] initWithPCMFormat:format
                                    frameCapacity:(AVAudioFrameCount)audioBuffer.frames];
  if (!pcmBuffer) {
    NSLog(@"Failed to create AVAudioPCMBuffer");
    return nil;
  }
  pcmBuffer.frameLength = (AVAudioFrameCount)audioBuffer.frames;
  for (int i = 0; i < audioBuffer.channels; i++) {
    float* sourceBuffer = [audioBuffer rawBufferForChannel:i];
    int16_t* targetBuffer = (int16_t*)pcmBuffer.int16ChannelData[i];
    for (int frame = 0; frame < audioBuffer.frames; frame++) {
      targetBuffer[frame] = sourceBuffer[frame];
    }
  }
  return pcmBuffer;
}

- (void)audioProcessingProcess:(RTC_OBJC_TYPE(RTCAudioBuffer) *)audioBuffer {
  // Processors execute on WebRTC's real-time audio thread. Never hold the
  // registration lock while running third-party DSP.
  NSArray* processors = [self processorSnapshot];
  const NSUInteger frameBytes = audioBuffer.frames * sizeof(float);
  while (_originalFrameBuffers.count < audioBuffer.channels) {
    [_originalFrameBuffers addObject:[NSMutableData dataWithLength:frameBytes]];
  }
  for (int channel = 0; channel < audioBuffer.channels; channel++) {
    NSMutableData* backup = _originalFrameBuffers[channel];
    if (backup.length != frameBytes) {
      backup.length = frameBytes;
    }
    memcpy(backup.mutableBytes, [audioBuffer rawBufferForChannel:channel], frameBytes);
  }

  for (id<ExternalAudioProcessingDelegate> processor in processors) {
    @try {
      [processor audioProcessingProcess:audioBuffer];
    } @catch (NSException* exception) {
      NSLog(@"Audio processor failed; restoring unprocessed microphone frame: %@", exception);
      for (int channel = 0; channel < audioBuffer.channels; channel++) {
        memcpy([audioBuffer rawBufferForChannel:channel],
               _originalFrameBuffers[channel].bytes, frameBytes);
      }
      [self removeFailedProcessor:processor];
    }
  }

  os_unfair_lock_lock(&_lock);
  NSArray* renderers = _renderers;
  os_unfair_lock_unlock(&_lock);
  if (renderers.count > 0) {
    AVAudioPCMBuffer* pcmBuffer = [self toPCMBuffer:audioBuffer];
    for (id<RTCAudioRenderer> renderer in renderers) {
      [renderer renderPCMBuffer:pcmBuffer];
    }
  }
}

- (void)audioProcessingRelease {
  for (id<ExternalAudioProcessingDelegate> processor in [self processorSnapshot]) {
    @try {
      [processor audioProcessingRelease];
    } @catch (NSException* exception) {
      NSLog(@"Audio processor release failed: %@", exception);
      [self removeFailedProcessor:processor];
    }
  }
}

@end
