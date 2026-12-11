# Capture audio processing

This fork exposes native post-capture processing insertion points for embedders
that ship their own DSP implementation. It does **not** bundle RNNoise or
DeepFilterNet, and adding a processor is not equivalent to toggling the
WebRTC `noiseSuppression` media constraint.

## Native extension points

- Android: `FlutterWebRTCPlugin.getAudioProcessingController().capturePostProcessing.addProcessor(...)`.
  Implement `AudioProcessingAdapter.ExternalAudioFrameProcessing`. The callback
  receives WebRTC's native audio frame buffer on the capture audio thread.
- iOS/macOS: retain an object implementing
  `ExternalAudioProcessingDelegate` and register it with
  `FlutterWebRTCPlugin.sharedSingleton.audioManager.capturePostProcessingAdapter`
  using `addProcessing:`. The callback receives WebRTC's float PCM
  `RTCAudioBuffer` on the capture audio thread.

Processors must be real-time safe: do not allocate large buffers, block, perform
I/O, or call Flutter/Dart from the callback. Keep DSP state per capture stream,
handle sample-rate/channel changes, and avoid hard gating that truncates quiet
speech. If a processor cannot process a frame, it should leave the input intact.

The adapters isolate registration from the real-time thread and detach a
processor that throws. On Apple platforms, a failing processor's current frame
is restored from the original PCM before audio is forwarded.

## Platform coverage

The native insertion points currently exist on Android, iOS and macOS only.
Windows, Linux and browser capture do not yet have equivalent processor hooks.
No bundled RNNoise/DeepFilterNet implementation is included in this branch.
