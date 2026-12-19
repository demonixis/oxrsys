// SPDX-License-Identifier: MPL-2.0
package com.oculus;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.util.Log;
import java.io.DataInputStream;
import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/** Optional game mix over a dedicated USB forward. No microphone or desktop capture. */
final class QuestAudio implements Runnable {
    private static final String TAG = "OXRSys-QuestAudio";
    private static final int PORT = 9947;
    private static final int LIMIT = 8192;
    private static final long STALL_NS = 250_000_000L;
    private volatile boolean active = true;
    private volatile ServerSocket server;
    private volatile Socket connection;

    void start() {
        new Thread(this, "Quest game audio").start();
    }

    void close() {
        active = false;
        try { ServerSocket s = server; if (s != null) s.close(); } catch (IOException ignored) {}
        try { Socket s = connection; if (s != null) s.close(); } catch (IOException ignored) {}
    }

    @Override public void run() {
        try (ServerSocket listener = new ServerSocket()) {
            server = listener;
            listener.setReuseAddress(true);
            listener.bind(new InetSocketAddress(InetAddress.getByName("127.0.0.1"), PORT), 1);
            Log.i(TAG, "USB audio listener ready");
            while (active) {
                try (Socket socket = listener.accept()) {
                    connection = socket;
                    if (!active) break;
                    socket.setSoTimeout(4000);
                    socket.setReceiveBufferSize(65536);
                    play(new DataInputStream(socket.getInputStream()));
                } catch (IOException | IllegalArgumentException | IllegalStateException ex) {
                    if (active) Log.w(TAG, "Audio connection ended: " + ex);
                } finally { connection = null; }
            }
        } catch (IOException ex) {
            if (active) Log.w(TAG, "Audio listener unavailable: " + ex);
        } finally { server = null; }
    }

    private void play(DataInputStream in) throws IOException {
        byte[] pcm = new byte[LIMIT * 16];
        ByteBuffer buffer = ByteBuffer.wrap(pcm).order(ByteOrder.LITTLE_ENDIAN);
        float[] samples = new float[LIMIT * 2];
        int sampleRate = 0, skipped = 0;
        long queued = 0, nextLog = 0;
        float peak = 0;
        AudioTrack track = null;
        try {
            while (active) {
                if (in.readInt() != 0x5150434d) throw new IOException("Invalid PCM header");
                int rate = Integer.reverseBytes(in.readInt());
                int stride = Integer.reverseBytes(in.readInt());
                int frames = Integer.reverseBytes(in.readInt());
                if (frames <= 0 || frames > LIMIT || (stride != 8 && stride != 16) ||
                        rate < 8000 || rate > 96000 || (sampleRate != 0 && rate != sampleRate))
                    throw new IOException("Invalid PCM format");
                in.readFully(pcm, 0, frames * stride);
                if (track == null) {
                    sampleRate = rate;
                    int minimum = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_STEREO,
                                                             AudioFormat.ENCODING_PCM_FLOAT);
                    if (minimum <= 0) throw new IOException("Unsupported game audio format");
                    track = new AudioTrack.Builder()
                        .setAudioAttributes(new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_GAME)
                            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                        .setAudioFormat(new AudioFormat.Builder().setSampleRate(rate)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                            .setEncoding(AudioFormat.ENCODING_PCM_FLOAT).build())
                        .setTransferMode(AudioTrack.MODE_STREAM)
                        .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                        .setBufferSizeInBytes(Math.max(minimum, rate * 8 / 20)).build();
                    track.play();
                    Log.i(TAG, "Game audio started at " + rate + " Hz, " + stride + " bytes per frame");
                }
                // Drop old complete blocks after a hitch instead of adding a permanent delay.
                if (in.available() > rate * stride / 16) { skipped += frames; continue; }
                buffer.rewind();
                for (int i = 0; i < frames * 2; ++i) {
                    float value = stride == 16 ? (float)buffer.getDouble() : buffer.getFloat();
                    samples[i] = Float.isFinite(value) ? Math.max(-1f, Math.min(value, 1f)) : 0f;
                    peak = Math.max(peak, Math.abs(samples[i]));
                }
                if (!writeBlock(track, samples, frames * 2)) break;
                queued += frames;
                if (queued >= nextLog) {
                    Log.i(TAG, "stereo frames=" + queued + " played=" + track.getPlaybackHeadPosition()
                          + " peak=" + peak + " underruns=" + track.getUnderrunCount() + " skipped=" + skipped);
                    nextLog = queued + sampleRate * 3L;
                    peak = 0;
                }
            }
        } finally {
            if (track != null) track.release();
        }
    }

    // Android can suspend the audio sink without waking a blocking writer.
    // Keep partial writes in order and leave the listener available for a fresh stream.
    private boolean writeBlock(AudioTrack track, float[] samples, int count) throws IOException {
        long stalledSince = 0;
        int offset = 0;
        while (active && offset < count) {
            int wrote = track.write(samples, offset, count - offset, AudioTrack.WRITE_NON_BLOCKING);
            if (wrote < 0) throw new IOException("AudioTrack write failed " + wrote);
            if (wrote > 0) {
                offset += wrote;
                stalledSince = 0;
                continue;
            }
            long now = System.nanoTime();
            if (stalledSince == 0) stalledSince = now;
            if (now - stalledSince >= STALL_NS) throw new IOException("AudioTrack stalled");
            try {
                Thread.sleep(2);
            } catch (InterruptedException ex) {
                Thread.currentThread().interrupt();
                throw new IOException("Audio write interrupted", ex);
            }
        }
        return offset == count;
    }
}
