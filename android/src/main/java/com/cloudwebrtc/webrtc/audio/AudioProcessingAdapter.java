package com.cloudwebrtc.webrtc.audio;

import org.webrtc.ExternalAudioProcessingFactory;

import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

public class AudioProcessingAdapter implements ExternalAudioProcessingFactory.AudioProcessing {
    public interface ExternalAudioFrameProcessing {
        void initialize(int sampleRateHz, int numChannels);

        void reset(int newRate);

        void process(int numBands, int numFrames, ByteBuffer buffer);
    }

    public AudioProcessingAdapter() {}
    // Immutable snapshots let the real-time audio thread iterate without holding a
    // monitor while DSP code runs. Registration/removal happens off the audio thread.
    private volatile List<ExternalAudioFrameProcessing> audioProcessors = Collections.emptyList();
    // Reused on the capture thread; allocation occurs only when frame size grows.
    private byte[] frameBackup = new byte[0];

    public synchronized void addProcessor(ExternalAudioFrameProcessing audioProcessor) {
        if (audioProcessor == null || audioProcessors.contains(audioProcessor)) return;
        List<ExternalAudioFrameProcessing> updated = new ArrayList<>(audioProcessors);
        updated.add(audioProcessor);
        audioProcessors = Collections.unmodifiableList(updated);
    }

    public synchronized void removeProcessor(ExternalAudioFrameProcessing audioProcessor) {
        if (!audioProcessors.contains(audioProcessor)) return;
        List<ExternalAudioFrameProcessing> updated = new ArrayList<>(audioProcessors);
        updated.remove(audioProcessor);
        audioProcessors = Collections.unmodifiableList(updated);
    }

    @Override
    public void initialize(int sampleRateHz, int numChannels) {
        for (ExternalAudioFrameProcessing processor : audioProcessors) {
            try {
                processor.initialize(sampleRateHz, numChannels);
            } catch (RuntimeException error) {
                // A broken optional processor must never prevent microphone startup.
                removeProcessor(processor);
            }
        }
    }

    @Override
    public void reset(int newRate) {
        for (ExternalAudioFrameProcessing processor : audioProcessors) {
            try {
                processor.reset(newRate);
            } catch (RuntimeException error) {
                removeProcessor(processor);
            }
        }
    }

    @Override
    public void process(int numBands, int numFrames, ByteBuffer buffer) {
        for (ExternalAudioFrameProcessing processor : audioProcessors) {
            // Preserve the exact input frame before each optional processor. If it
            // throws after partially writing, restore the original PCM and detach
            // it so the caller receives clean, unprocessed audio for this frame.
            int position = buffer.position();
            int limit = buffer.limit();
            int frameBytes = limit - position;
            if (frameBackup.length < frameBytes) {
                frameBackup = new byte[frameBytes];
            }
            buffer.get(frameBackup, 0, frameBytes);
            buffer.position(position);
            try {
                processor.process(numBands, numFrames, buffer);
                // Keep the frame window stable for the next registered processor.
                buffer.limit(limit);
                buffer.position(position);
            } catch (RuntimeException error) {
                buffer.limit(limit);
                buffer.position(position);
                buffer.put(frameBackup, 0, frameBytes);
                buffer.position(position);
                buffer.limit(limit);
                removeProcessor(processor);
            }
        }
    }
}
