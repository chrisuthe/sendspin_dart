import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:sendspin_dart/sendspin_dart.dart';

import 'support/connected.dart';
import 'support/fake_server.dart';
import 'test_identity.dart';

void main() {
  group('Sendspin 1.0.0-rc2 conformance', () {
    test('unpaired session omits and ignores set_output_delay when paired records exist',
        () {
      final pairing = SendspinPairing.inMemory(
        records: [
          SendspinPairingRecord(
            serverId: 'other-server',
            longTermPsk: Uint8List.fromList(List<int>.filled(32, 7)),
          ),
        ],
      );
      final protocol = SendspinProtocol(
        playerName: 'Kiosk',
        identity: testIdentity,
        bufferSeconds: 5,
        unpairedAccess: true,
        pairing: pairing,
      );
      addTearDown(protocol.dispose);

      var delayChanged = 0;
      protocol.onOutputDelayChanged = (_) => delayChanged++;

      final server = connect(protocol);
      final state =
          (jsonDecode(protocol.buildClientState())['payload'] as Map)['player']
              as Map;
      expect(state['supported_commands'], isNot(contains('set_output_delay')));
      expect(state['supported_commands'], containsAll(['volume', 'mute']));

      server.sendJson('server/command', {
        'player': {'command': 'set_output_delay', 'output_delay_ms': 250},
      });
      expect(protocol.outputDelayMs, 0);
      expect(delayChanged, 0);
    });

    test('paired session advertises and accepts set_output_delay', () {
      final psk = Uint8List.fromList(List<int>.filled(32, 9));
      final server = FakeServer(psk: psk, pskCategory: 'lt');
      final pairing = SendspinPairing.inMemory(
        records: [
          SendspinPairingRecord(serverId: server.serverId, longTermPsk: psk),
        ],
      );
      final protocol = SendspinProtocol(
        playerName: 'Kiosk',
        identity: testIdentity,
        bufferSeconds: 5,
        unpairedAccess: false,
        pairing: pairing,
      );
      addTearDown(protocol.dispose);

      connect(protocol, server: server);
      final state =
          (jsonDecode(protocol.buildClientState())['payload'] as Map)['player']
              as Map;
      expect(state['supported_commands'], contains('set_output_delay'));

      server.sendJson('server/command', {
        'player': {'command': 'set_output_delay', 'output_delay_ms': 125},
      });
      expect(protocol.outputDelayMs, 125);
    });

    test('ignores player stream/start and audio chunks when playback activity is absent',
        () {
      final protocol = SendspinProtocol(
        playerName: 'Kiosk',
        identity: testIdentity,
        bufferSeconds: 5,
        unpairedAccess: true,
      );
      addTearDown(protocol.dispose);

      var configs = 0;
      var frames = 0;
      final closes = <String>[];
      protocol.onStreamConfig = (_) => configs++;
      protocol.onAudioFrame = (_) => frames++;
      protocol.onClose = closes.add;

      final server = connect(protocol, activities: const [], roles: const ['player@v1']);
      server.sendJson('stream/start', {
        'player': {
          'codec': 'pcm',
          'channels': 2,
          'sample_rate': 48000,
          'bit_depth': 16,
        },
      });
      // Even a short audio chunk is discarded (not a protocol error) without playback.
      server.sendMessage(Uint8List.fromList([4, 1, 2]));
      expect(configs, 0);
      expect(frames, 0);
      expect(closes, isEmpty);
    });

    test('closes connection on audio chunk shorter than 13 bytes during playback',
        () {
      final protocol = SendspinProtocol(
        playerName: 'Kiosk',
        identity: testIdentity,
        bufferSeconds: 5,
        unpairedAccess: true,
      );
      addTearDown(protocol.dispose);

      final closes = <String>[];
      protocol.onClose = closes.add;

      final server = connect(protocol);
      server.sendMessage(Uint8List.fromList([4, 0, 1, 2]));
      expect(closes, hasLength(1));
    });

    test('closes connection on malformed group_id in group/update', () {
      final protocol = SendspinProtocol(
        playerName: 'Kiosk',
        identity: testIdentity,
        bufferSeconds: 5,
        unpairedAccess: true,
      );
      addTearDown(protocol.dispose);

      final closes = <String>[];
      protocol.onClose = closes.add;

      final server = connect(protocol);
      server.sendJson('group/update', {
        'playback_state': 'playing',
        'group_id': 'not-43-base64url-chars',
        'group_name': 'Kitchen',
      });
      expect(closes, hasLength(1));
    });

    test('truncates player name and device_info fields to 64 UTF-8 bytes', () {
      final longName = '🎵' * 30; // 120 UTF-8 bytes
      final protocol = SendspinProtocol(
        playerName: longName,
        identity: testIdentity,
        bufferSeconds: 5,
        unpairedAccess: true,
        deviceInfo: DeviceInfo(
          productName: 'A' * 80,
          manufacturer: 'B' * 80,
          softwareVersion: 'C' * 80,
        ),
      );
      addTearDown(protocol.dispose);

      final payload =
          jsonDecode(protocol.buildClientHello())['payload'] as Map<String, dynamic>;
      expect(utf8.encode(payload['name'] as String).length, lessThanOrEqualTo(64));
      final info = payload['device_info'] as Map<String, dynamic>;
      expect(utf8.encode(info['product_name'] as String).length, 64);
      expect(utf8.encode(info['manufacturer'] as String).length, 64);
      expect(utf8.encode(info['software_version'] as String).length, 64);
    });

    test('stream/clear with from_timestamp keeps earlier buffered audio in SendspinPlayer',
        () {
      final player = SendspinPlayer(
        playerName: 'Kiosk',
        identity: testIdentity,
        bufferSeconds: 5,
        unpairedAccess: true,
      );
      addTearDown(player.dispose);

      final server = connect(player);
      player.protocol.clock.update(0, 100, 1);
      player.protocol.clock.update(0, 100, 2);

      server.sendJson('stream/start', {
        'player': {
          'codec': 'pcm',
          'channels': 2,
          'sample_rate': 48000,
          'bit_depth': 16,
        },
      });

      Uint8List makeChunk(int tsUs, int sampleVal) {
        final pcm = Int16List(480 * 2)..fillRange(0, 480 * 2, sampleVal);
        final out = Uint8List(13 + pcm.lengthInBytes);
        final bd = ByteData.view(out.buffer);
        bd.setUint8(0, 4);
        bd.setInt64(1, tsUs, Endian.big);
        bd.setUint32(9, 100000, Endian.big);
        out.setRange(13, out.length, pcm.buffer.asUint8List());
        return out;
      }

      server.sendMessage(makeChunk(1000000, 111));
      server.sendMessage(makeChunk(1010000, 222));
      server.sendMessage(makeChunk(1020000, 333));

      int? clearedFrom;
      final prev = player.protocol.onStreamClear;
      player.protocol.onStreamClear = (fromUs) {
        clearedFrom = fromUs;
        prev?.call(fromUs);
      };

      server.sendJson('stream/clear', {
        'server_transmitted': 990000,
        'from_timestamp': 1010000,
      });
      expect(clearedFrom, 1010000);

      // Replace audio from 1010000 onward.
      server.sendMessage(makeChunk(1010000, 444));
      final first = player.pullSamples(480 * 2, outputTimeUs: 1000000);
      final second = player.pullSamples(480 * 2, outputTimeUs: 1010000);
      expect(first[0], 111);
      expect(second[0], 444);
    });
  });
}
