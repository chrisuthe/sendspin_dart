import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:sendspin_dart/sendspin_dart.dart';

const _rate = 48000;
const _channels = 2;

/// 10 ms of stereo audio at 48 kHz.
const _pullFrames = 480;
const _pullUs = 10000;

/// A chunk of [frames] stereo frames whose samples identify their position:
/// the left sample of frame `i` is `first + i`, the right one its negative.
Int16List _ramp(int first, int frames, {int channels = _channels}) {
  final samples = Int16List(frames * channels);
  for (var i = 0; i < frames; i++) {
    samples[i * channels] = first + i;
    if (channels > 1) samples[i * channels + 1] = -(first + i);
  }
  return samples;
}

/// The left-channel value of each output frame.
List<int> _left(Int16List out, {int channels = _channels}) =>
    [for (var i = 0; i < out.length; i += channels) out[i]];

SendspinBuffer _buffer({int Function(int)? serverToLocalUs}) => SendspinBuffer(
      serverToLocalUs: serverToLocalUs ?? (t) => t,
      maxBufferMs: 10000,
    );

void _add(SendspinBuffer b, int timestampUs, Int16List samples,
        {int sampleRate = _rate, int channels = _channels}) =>
    b.addChunk(timestampUs, samples,
        sampleRate: sampleRate, channels: channels);

/// Adds [seconds] of contiguous 10 ms chunks starting at [startUs]; frame `n`
/// of the stream carries the value `1 + n` (wrapping within int16).
void _addStream(SendspinBuffer b, int startUs, {double seconds = 1}) {
  final chunks = (seconds * 100).round();
  for (var c = 0; c < chunks; c++) {
    final samples = Int16List(_pullFrames * _channels);
    for (var i = 0; i < _pullFrames; i++) {
      final v = ((1 + c * _pullFrames + i) % 30000) + 1;
      samples[i * 2] = v;
      samples[i * 2 + 1] = -v;
    }
    _add(b, startUs + c * _pullUs, samples);
  }
}

/// A buffer whose clock mapping can be shifted: with `skewUs = -500` all
/// audio becomes due 500 µs earlier, i.e. playback is suddenly 500 µs late.
class _Skewed {
  int skewUs = 0;
  late final SendspinBuffer buffer =
      SendspinBuffer(serverToLocalUs: (t) => t + skewUs, maxBufferMs: 10000);
}

void main() {
  group('scheduling against the local clock', () {
    test('returns silence when nothing is buffered', () {
      final b = _buffer();
      expect(b.pullSamples(960, 0), everyElement(0));
    });

    test('plays a chunk at the local time of its timestamp', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      final out = b.pullSamples(_pullFrames * 2, 1000000);
      expect(_left(out), List.generate(_pullFrames, (i) => 100 + i));
      expect(out[1], -100, reason: 'channels stay interleaved');
    });

    test('holds a chunk whose time has not come', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      expect(b.pullSamples(_pullFrames * 2, 500000), everyElement(0));
      expect(b.bufferDepthMs, 10, reason: 'nothing was consumed');
    });

    test('starts mid-pull with silence in front when early', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      // The pull begins 5 ms (240 frames) before the chunk is due.
      final left = _left(b.pullSamples(_pullFrames * 2, 995000));
      expect(left.sublist(0, 240), everyElement(0));
      expect(left.sublist(240), List.generate(240, (i) => 100 + i));
    });

    test('drops a leading prefix when late', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      // The pull begins 5 ms after the chunk was due.
      final left = _left(b.pullSamples(_pullFrames * 2, 1005000));
      expect(left.sublist(0, 240), List.generate(240, (i) => 340 + i));
      expect(left.sublist(240), everyElement(0), reason: 'ran out of audio');
    });

    test('drops whole chunks that are entirely in the past', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      _add(b, 1010000, _ramp(1000, _pullFrames));
      final left = _left(b.pullSamples(_pullFrames * 2, 1010000));
      expect(left.first, 1000);
    });

    test('translates timestamps through the supplied clock mapping', () {
      // server = local + 2 s
      final b = _buffer(serverToLocalUs: (t) => t - 2000000);
      _add(b, 3000000, _ramp(100, _pullFrames));
      expect(_left(b.pullSamples(_pullFrames * 2, 1000000)).first, 100);
    });

    test('plays contiguous chunks back to back without corrections', () {
      final b = _buffer();
      _addStream(b, 1000000);
      final played = <int>[];
      for (var p = 0; p < 100; p++) {
        played.addAll(
            _left(b.pullSamples(_pullFrames * 2, 1000000 + p * _pullUs)));
      }
      expect(played, List.generate(48000, (i) => ((1 + i) % 30000) + 1));
      expect(b.framesDropped, 0);
      expect(b.framesInserted, 0);
      expect(b.resyncCount, 1, reason: 'only the startup snap');
    });

    test('chunks may arrive out of order', () {
      final b = _buffer();
      _add(b, 1010000, _ramp(1000, _pullFrames));
      _add(b, 1000000, _ramp(100, _pullFrames));
      expect(_left(b.pullSamples(_pullFrames * 2, 1000000)).first, 100);
      expect(_left(b.pullSamples(_pullFrames * 2, 1010000)).first, 1000);
    });

    test('a duplicate timestamp is ignored', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      _add(b, 1000000, _ramp(900, _pullFrames));
      expect(b.bufferDepthMs, 10);
      expect(_left(b.pullSamples(_pullFrames * 2, 1000000)).first, 100);
    });
  });

  group('output delay', () {
    test('is subtracted from the translated timestamp', () {
      final b = _buffer()..outputDelayMs = 100;
      _add(b, 1000000, _ramp(100, _pullFrames));
      // Due 100 ms earlier on the local clock.
      expect(b.pullSamples(_pullFrames * 2, 800000), everyElement(0));
      expect(_left(b.pullSamples(_pullFrames * 2, 900000)).first, 100);
    });

    test('an increase mid-stream skips ahead and playback continues', () {
      final b = _buffer();
      _addStream(b, 1000000);
      b.pullSamples(_pullFrames * 2, 1000000);
      b.outputDelayMs = 50;
      // Everything is now due 50 ms earlier: 2400 frames are skipped.
      final left = _left(b.pullSamples(_pullFrames * 2, 1010000));
      expect(left.first, 1 + 480 + 2400 + 1);
      expect(b.resyncCount, 2);
    });

    test('a decrease mid-stream waits with silence and stays operational', () {
      final b = _buffer()..outputDelayMs = 50;
      _addStream(b, 1000000);
      b.pullSamples(_pullFrames * 2, 950000);
      b.outputDelayMs = 0;
      // The next frame is now due 50 ms later.
      for (var p = 1; p <= 5; p++) {
        expect(b.pullSamples(_pullFrames * 2, 950000 + p * _pullUs),
            everyElement(0));
      }
      final left = _left(b.pullSamples(_pullFrames * 2, 1010000));
      expect(left.first, 1 + 480 + 1);
    });
  });

  group('one-shot resynchronization', () {
    test('an underrun is followed by a snap to the next chunk', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      b.pullSamples(_pullFrames * 2, 1000000);
      expect(b.pullSamples(_pullFrames * 2, 1010000), everyElement(0));

      // Audio resumes 30 ms later, 2 ms into a pull.
      _add(b, 1042000, _ramp(500, _pullFrames));
      final left = _left(b.pullSamples(_pullFrames * 2, 1040000));
      expect(left.sublist(0, 96), everyElement(0));
      expect(left[96], 500);
    });

    test('a missing chunk becomes silence of the same length', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      // The chunk for 1.010 s never arrives.
      _add(b, 1020000, _ramp(2000, _pullFrames));
      _left(b.pullSamples(_pullFrames * 2, 1000000));
      expect(b.pullSamples(_pullFrames * 2, 1010000), everyElement(0));
      expect(_left(b.pullSamples(_pullFrames * 2, 1020000)).first, 2000);
    });

    test('a gap inside one pull is filled with silence in place', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, 240));
      // 5 ms of audio, a 2 ms hole, then more audio.
      _add(b, 1007000, _ramp(700, 240));
      final left = _left(b.pullSamples(_pullFrames * 2, 1000000));
      expect(left.sublist(0, 240), List.generate(240, (i) => 100 + i));
      expect(left.sublist(240, 336), everyElement(0));
      expect(left[336], 700);
    });

    test('a sub-millisecond gap between chunks is kept as silence', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, 240));
      // 5 ms of audio, a 500 µs hole (24 frames), then more audio.
      _add(b, 1005500, _ramp(700, 240));
      final left = _left(b.pullSamples(600 * 2, 1000000));
      expect(left.sublist(0, 240), List.generate(240, (i) => 100 + i));
      expect(left.sublist(240, 264), everyElement(0));
      expect(left.sublist(264, 504), List.generate(240, (i) => 700 + i));
      expect(b.framesDropped + b.framesInserted, 0);
    });

    test('a small overlap between chunks is trimmed from the later one', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, 240));
      // Starts 250 µs (12 frames) before the first chunk ends.
      _add(b, 1004750, _ramp(700, 240));
      final left = _left(b.pullSamples(_pullFrames * 2, 1000000));
      expect(left[239], 339);
      expect(left[240], 712);
    });

    test('a chunk boundary does not undo a soft correction in progress', () {
      // Running 500 µs late and correcting one frame per pull: reaching the
      // next (contiguous) chunk must not jump the remaining error away.
      final s = _Skewed();
      final b = s.buffer;
      for (var c = 0; c < 40; c++) {
        _add(b, 1000000 + c * 5000, _ramp(1 + c * 240, 240));
      }
      b.pullSamples(_pullFrames * 2, 1000000);
      s.skewUs = -500;
      final left = _left(b.pullSamples(_pullFrames * 2, 1010000));
      expect(b.framesDropped, 1);
      expect(left.first, 1 + 480 + 1);
      expect(left.last, left.first + 479, reason: 'contiguous across chunks');
    });

    test('an error between 1 ms and 51 ms is soft-corrected without snapping',
        () {
      final s = _Skewed();
      final b = s.buffer;
      _addStream(b, 1000000, seconds: 5);
      b.pullSamples(_pullFrames * 2, 1000000);
      // The clock estimate moves: all audio is now due 5 ms earlier.
      s.skewUs = -5000;
      for (var p = 1; p <= 200; p++) {
        b.pullSamples(_pullFrames * 2, 1000000 + p * _pullUs);
      }
      expect(b.resyncCount, 1,
          reason: 'RC2 soft-corrects errors up to 50 ms without snapping');
      expect(b.framesDropped, greaterThan(0));
      expect(b.syncErrorUs.abs(), lessThan(SendspinBuffer.deadbandUs * 2));
    });

    test('an error beyond 51 ms is corrected in one step, not gradually', () {
      final s = _Skewed();
      final b = s.buffer;
      _addStream(b, 1000000);
      b.pullSamples(_pullFrames * 2, 1000000);
      // Beyond what ±0.5% can converge in 10 seconds: snaps in one shot.
      s.skewUs = -60000;
      final left = _left(b.pullSamples(_pullFrames * 2, 1010000));
      expect(left.first, 1 + 480 + 2880 + 1);
      expect(b.resyncCount, 2);
      expect(b.framesDropped, 0, reason: 'a resync is not a soft correction');
    });

    test('clearFrom discards chunks at or after from_timestamp and keeps earlier',
        () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      _add(b, 1010000, _ramp(1000, _pullFrames));
      _add(b, 1020000, _ramp(2000, _pullFrames));

      b.clearFrom(1010000);
      expect(b.bufferDepthMs, 10);
      // Earlier chunk plays uninterrupted; new replacement audio at 1010000 plays next.
      _add(b, 1010000, _ramp(5000, _pullFrames));
      expect(_left(b.pullSamples(_pullFrames * 2, 1000000)).first, 100);
      expect(_left(b.pullSamples(_pullFrames * 2, 1010000)).first, 5000);
      expect(b.resyncCount, 1);
    });

    test('flush discards everything and the next chunk starts cleanly', () {
      final b = _buffer();
      _addStream(b, 1000000);
      b.pullSamples(_pullFrames * 2, 1000000);
      b.flush();
      expect(b.bufferDepthMs, 0);
      expect(b.pullSamples(_pullFrames * 2, 1010000), everyElement(0));

      _add(b, 5000000, _ramp(100, _pullFrames));
      expect(_left(b.pullSamples(_pullFrames * 2, 5000000)).first, 100);
    });
  });

  group('late chunks', () {
    test('a chunk that arrives after its time has passed is dropped', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      b.pullSamples(_pullFrames * 2, 1000000);
      b.pullSamples(_pullFrames * 2, 1010000);

      _add(b, 1005000, _ramp(900, 240));
      expect(b.bufferDepthMs, 0);
      expect(b.lateChunksDropped, 1);
    });

    test('a chunk that is only partly late is kept', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      b.pullSamples(_pullFrames * 2, 1000000);
      _add(b, 1005000, _ramp(900, _pullFrames));
      expect(b.bufferDepthMs, 10);
    });
  });

  group('steady-state correction', () {
    /// Plays one second with the output clock running [ppm] parts per
    /// million fast (positive) or slow relative to the audio, and returns
    /// the buffer.
    SendspinBuffer playWithDrift(int ppm, {int pullFrames = _pullFrames}) {
      final b = _buffer();
      _addStream(b, 1000000, seconds: 3);
      final pullUs = pullFrames * 1000000 / _rate;
      final pulls = (2 * _rate / pullFrames).round();
      for (var p = 0; p < pulls; p++) {
        final t = 1000000 + p * pullUs * (1 + ppm / 1e6);
        b.pullSamples(pullFrames * 2, t.round());
      }
      return b;
    }

    test('an error inside the dead band is left alone', () {
      final s = _Skewed();
      final b = s.buffer;
      _addStream(b, 1000000);
      b.pullSamples(_pullFrames * 2, 1000000);
      // 60 µs late: under the 100 µs dead band.
      s.skewUs = -60;
      final left = _left(b.pullSamples(_pullFrames * 2, 1010000));
      expect(left.first, 1 + 480 + 1);
      expect(b.framesDropped, 0);
      expect(b.framesInserted, 0);
      expect(b.syncErrorUs, 60);
    });

    test('running late drops single frames to catch up', () {
      final b = playWithDrift(200);
      expect(b.framesDropped, greaterThan(0));
      expect(b.framesInserted, 0);
      expect(b.resyncCount, 1, reason: 'drift is absorbed without resyncing');
      expect(b.syncErrorUs.abs(), lessThan(200));
    });

    test('running early duplicates single frames to wait', () {
      final b = playWithDrift(-200);
      expect(b.framesInserted, greaterThan(0));
      expect(b.framesDropped, 0);
      expect(b.resyncCount, 1);
      expect(b.syncErrorUs.abs(), lessThan(200));
    });

    test('corrects by one frame per 10 ms pull at 48 kHz', () {
      final s = _Skewed();
      final b = s.buffer;
      _addStream(b, 1000000);
      b.pullSamples(_pullFrames * 2, 1000000);
      // 500 µs late: 24 frames behind, but only one is dropped now.
      s.skewUs = -500;
      final left = _left(b.pullSamples(_pullFrames * 2, 1010000));
      expect(b.framesDropped, 1);
      expect(left.first, 1 + 480 + 1 + 1);
      // The rest of the pull is untouched audio.
      expect(left.last, left.first + 479);
    });

    test('a duplicated frame repeats and the rest is bit-exact', () {
      final s = _Skewed();
      final b = s.buffer;
      _addStream(b, 1000000);
      b.pullSamples(_pullFrames * 2, 1000000);
      // 500 µs early.
      s.skewUs = 500;
      final left = _left(b.pullSamples(_pullFrames * 2, 1010000));
      expect(b.framesInserted, 1);
      expect(left[0], left[1]);
      expect(left.last, left[1] + 478);
    });

    test('a long pull may take several steps, a short one waits its turn', () {
      // 100 ms pulls: five 21 µs steps fit under the limit.
      final long = _Skewed();
      _addStream(long.buffer, 1000000);
      long.buffer.pullSamples(4800 * 2, 1000000);
      long.skewUs = -900;
      long.buffer.pullSamples(4800 * 2, 1100000);
      expect(long.buffer.framesDropped, 5);
    });

    test('the correction rate stays within 0.5% over any 150 ms', () {
      for (final pullFrames in [64, 128, 480, 1024, 4800]) {
        final s = _Skewed();
        final b = s.buffer;
        _addStream(b, 1000000, seconds: 3);
        final pullUs = pullFrames * 1000000 / _rate;
        final history = <(double, int)>[];
        var corrected = 0;
        for (var p = 0; p * pullUs < 2000000; p++) {
          final t = 1000000 + p * pullUs;
          // Aligned at startup, then the audio is 900 µs behind: an error
          // that always wants correcting but never forces a resync.
          if (p == 1) s.skewUs = -900;
          b.pullSamples(pullFrames * 2, t.round());
          final now = b.framesDropped + b.framesInserted;
          history.add((t, now - corrected));
          corrected = now;
          // Sum corrections over the trailing 150 ms.
          final window = history
              .where((h) => h.$1 > t - 150000)
              .fold<int>(0, (sum, h) => sum + h.$2);
          expect(window, lessThanOrEqualTo((0.005 * 0.150 * _rate).floor()),
              reason: 'pull of $pullFrames frames at ${t.round()} us');
        }
        expect(corrected, greaterThan(0), reason: 'pull of $pullFrames frames');
        expect(b.resyncCount, 1, reason: 'pull of $pullFrames frames');
      }
    });

    test('scales the step with the sample rate', () {
      SendspinBuffer at(int rate) {
        final s = _Skewed();
        final b = s.buffer;
        final frames = rate ~/ 100;
        for (var c = 0; c < 10; c++) {
          b.addChunk(1000000 + c * 10000, Int16List(frames * 2),
              sampleRate: rate, channels: 2);
        }
        b.pullSamples(frames * 2, 1000000);
        s.skewUs = -500;
        b.pullSamples(frames * 2, 1010000);
        return b;
      }

      expect(at(44100).framesDropped, 1);
      expect(at(96000).framesDropped, 2);
      expect(at(192000).framesDropped, 4);
    });
  });

  group('output clock', () {
    /// Plays ten minutes of [rate] audio in [pullFrames] pulls, with the
    /// time passed for each pull off by up to [jitterUs] either way.
    SendspinBuffer playJittery(int rate, int pullFrames, int jitterUs) {
      final b = _buffer();
      final pullUs = pullFrames * 1000000 / rate;
      const totalUs = 600 * 1000000;
      var nextChunkUs = 1000000;
      var seed = 12345;
      for (var p = 0; p * pullUs < totalUs; p++) {
        final t = 1000000 + p * pullUs;
        // Keep about a second of 20 ms chunks buffered ahead.
        while (nextChunkUs < t + 1000000) {
          b.addChunk(nextChunkUs, Int16List(rate ~/ 50 * 2),
              sampleRate: rate, channels: 2);
          nextChunkUs += 20000;
        }
        seed = (seed * 1103515245 + 12345) & 0x7fffffff;
        final jitter =
            jitterUs == 0 ? 0 : (seed % (2 * jitterUs + 1)) - jitterUs;
        b.pullSamples(pullFrames * 2, t.round() + jitter);
      }
      return b;
    }

    test('jitter in the reported output time is not chased', () {
      // A real audio callback reports "now + latency" with scheduling
      // noise. The audio itself is exactly on time throughout.
      for (final jitterUs in [150, 500, 1500]) {
        final b = playJittery(48000, 480, jitterUs);
        expect(b.resyncCount, 1, reason: '±$jitterUs µs of jitter');
        // Ten minutes is 28.8 million frames; a real 100 ppm drift would
        // need about 2900 corrections.
        expect(b.framesDropped + b.framesInserted, lessThan(200),
            reason: '±$jitterUs µs of jitter over ten minutes');
      }
    });

    test('a steady drift of the output device is followed without lag', () {
      // The device's sample clock runs 100 ppm fast and its reports jitter
      // by ±500 µs. The drift is real and is corrected frame by frame; the
      // jitter is not chased.
      final b = _buffer();
      const pullUs = 10000.0;
      var nextChunkUs = 1000000;
      var seed = 99;
      var worstUs = 0;
      for (var p = 0; p < 30000; p++) {
        final t = 1000000 + p * pullUs * (1 + 100 / 1e6);
        while (nextChunkUs < t + 1000000) {
          b.addChunk(nextChunkUs, Int16List(960 * 2),
              sampleRate: _rate, channels: 2);
          nextChunkUs += 20000;
        }
        seed = (seed * 1103515245 + 12345) & 0x7fffffff;
        b.pullSamples(_pullFrames * 2, t.round() + (seed % 1001) - 500);
        // Let the loop settle before judging the error.
        if (p > 2000 && b.syncErrorUs.abs() > worstUs) {
          worstUs = b.syncErrorUs.abs();
        }
      }
      expect(b.resyncCount, 1);
      // 300 s at 100 ppm is 30 ms: 1440 frames at 48 kHz.
      expect(b.framesDropped, inInclusiveRange(1380, 1500));
      expect(b.framesInserted, lessThan(20));
      expect(worstUs, lessThan(250));
    });

    test('resetOutputClock makes the next reported time authoritative', () {
      // The backend latency really changed by 2 ms: too small to be told
      // from jitter, so the consumer says so.
      final b = _buffer();
      _addStream(b, 1000000);
      b.pullSamples(_pullFrames * 2, 1000000);
      b.resetOutputClock();
      final left = _left(b.pullSamples(_pullFrames * 2, 1012000));
      expect(left.first, 1 + 480 + 96 + 1);
    });

    test('a jump in the reported time is taken as a real discontinuity', () {
      final b = _buffer();
      _addStream(b, 1000000);
      b.pullSamples(_pullFrames * 2, 1000000);
      // The consumer stalled: its next pull is 30 ms further on.
      final left = _left(b.pullSamples(_pullFrames * 2, 1040000));
      expect(left.first, 1 + 4 * 480 + 1);
    });

    test('buffer depth stays exact over an hour of awkward pull sizes', () {
      // 960-frame chunks consumed 128 frames at a time: the two do not
      // divide evenly in microseconds.
      final b = _buffer();
      const pullFrames = 128;
      final pullUs = pullFrames * 1000000 / _rate;
      var nextChunkUs = 1000000;
      for (var p = 0; p * pullUs < 3600 * 1000000; p++) {
        final t = 1000000 + p * pullUs;
        while (nextChunkUs < t + 500000) {
          b.addChunk(nextChunkUs, Int16List(960 * 2),
              sampleRate: _rate, channels: 2);
          nextChunkUs += 20000;
        }
        b.pullSamples(pullFrames * 2, t.round());
      }
      expect(b.bufferDepthMs, inInclusiveRange(480, 520));
      expect(b.resyncCount, 1);
      expect(b.framesDropped + b.framesInserted, 0);
    });

    test('44.1 kHz with irregular pulls needs no correction', () {
      final b = playJittery(44100, 512, 0);
      expect(b.resyncCount, 1);
      expect(b.framesDropped + b.framesInserted, 0);
      expect(b.syncErrorUs.abs(), lessThan(30));
    });
  });

  group('awkward pulls', () {
    test('a count that is not a whole number of frames is floored', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      final out = b.pullSamples(961, 1000000);
      expect(out, hasLength(961));
      expect(out[958], 100 + 479);
      expect(out[960], 0, reason: 'the odd sample is silence');
    });

    test('a zero-length pull returns nothing and does not throw', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      expect(b.pullSamples(0, 1000000), isEmpty);
    });
  });

  group('format changes', () {
    test('chunks keep the format they were added with', () {
      final b = _buffer();
      final changes = <(int, int)>[];
      b.onFormatChange = (rate, channels, _) => changes.add((rate, channels));

      _add(b, 1000000, _ramp(100, _pullFrames));
      // The next chunk continues the timeline at 44.1 kHz mono.
      _add(b, 1010000, _ramp(5000, 441, channels: 1),
          sampleRate: 44100, channels: 1);

      expect(_left(b.pullSamples(_pullFrames * 2, 1000000)).last, 579);
      expect(changes, isEmpty, reason: 'still inside the 48 kHz audio');

      // Reaching the new chunk reports the change and plays nothing of it
      // into a pull that was sized for the old format.
      expect(b.pullSamples(_pullFrames * 2, 1010000), everyElement(0));
      expect(changes, [(44100, 1)]);
      expect(b.sampleRate, 44100);
      expect(b.channels, 1);

      // The consumer now pulls in the new format and gets the new audio at
      // the right place on the timeline.
      final out = b.pullSamples(441, 1020000);
      expect(out, everyElement(0), reason: 'that audio was due at 1.010 s');
    });

    test('a format change mid-pull ends that pull with silence', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, 240));
      _add(b, 1005000, _ramp(5000, 441, channels: 1),
          sampleRate: 44100, channels: 1);
      final left = _left(b.pullSamples(_pullFrames * 2, 1000000));
      expect(left.sublist(0, 240), List.generate(240, (i) => 100 + i));
      expect(left.sublist(240), everyElement(0));
    });

    test('the first chunk sets the format without a change notification', () {
      final b = _buffer();
      var changes = 0;
      b.onFormatChange = (_, __, ___) => changes++;
      _add(b, 1000000, _ramp(100, 441, channels: 1),
          sampleRate: 44100, channels: 1);
      expect(b.pullSamples(441, 1000000).first, 100);
      expect(changes, 0);
    });

    test('new-format audio plays on schedule after the switch', () {
      final b = _buffer();
      _add(b, 1000000, _ramp(100, _pullFrames));
      for (var c = 0; c < 5; c++) {
        _add(b, 1010000 + c * 10000, _ramp(5000 + c * 441, 441, channels: 1),
            sampleRate: 44100, channels: 1);
      }
      b.pullSamples(_pullFrames * 2, 1000000);
      b.pullSamples(_pullFrames * 2, 1010000); // reports the change
      // Pulling 10 ms of mono 44.1 kHz for the slot starting at 1.020 s.
      expect(b.pullSamples(441, 1020000).first, 5441);
    });
  });

  group('buffer accounting', () {
    test('bufferDepthMs counts what has not been played', () {
      final b = _buffer();
      _addStream(b, 1000000, seconds: 0.5);
      expect(b.bufferDepthMs, 500);
      b.pullSamples(_pullFrames * 2, 1000000);
      expect(b.bufferDepthMs, 490);
    });

    test('a single chunk longer than maxBufferMs is not kept', () {
      final b = SendspinBuffer(serverToLocalUs: (t) => t, maxBufferMs: 100);
      _add(b, 1000000, _ramp(1, 48000 * 150 ~/ 1000));
      expect(b.bufferDepthMs, 0);
    });

    test('the oldest audio is trimmed beyond maxBufferMs', () {
      final b = SendspinBuffer(serverToLocalUs: (t) => t, maxBufferMs: 100);
      _addStream(b, 1000000, seconds: 0.5);
      expect(b.bufferDepthMs, 100);
      // What is left is the newest 100 ms.
      final left = _left(b.pullSamples(_pullFrames * 2, 1400000));
      expect(left.first, 1 + 40 * 480 + 1);
    });
  });
}
