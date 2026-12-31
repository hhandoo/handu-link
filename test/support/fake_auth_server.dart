// The library has no server side; its key exchange and message codecs are
// used here so this stays small.
// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/kex/kex_x25519.dart';
import 'package:dartssh2/src/message/msg_kex.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:handu_link/domain/services/ssh_key_codec.dart';
import 'package:handu_link/features/ssh/handshake_reader.dart';
import 'package:pointycastle/export.dart' as pc;

/// A server that only signs clients in, by a script: for the logins a
/// throwaway sshd cannot offer without PAM (a key and then a code, a
/// one-time password that calls itself one, a changed prompt).
///
/// Real key exchange and encryption (curve25519, ssh-ed25519, aes256-ctr,
/// hmac-sha2-256), so the client under test runs unchanged.
class FakeAuthServer {
  FakeAuthServer._(this._server, this._hostKey);

  final ServerSocket _server;
  final SSHKeyPair _hostKey;
  final _sockets = <Socket>[];
  int get port => _server.port;

  /// The methods a login needs, in this order; any one of a step's.
  List<Set<String>> steps = [
    {'password'},
  ];
  bool acceptKey = true;
  String password = 'right';

  /// The keyboard-interactive questions, each with the answer it wants.
  /// The verdict comes after the last.
  List<({String prompt, String answer, bool echo})> questions = [];

  /// What clients did, in order: `publickey`, `password:<what>`,
  /// `keyboard-interactive`, `answer:<what>`.
  final events = <String>[];
  int connections = 0;

  static Future<FakeAuthServer> start() async {
    final key = await SshKeyCodec.generate(KeyAlgorithmChoice.ed25519);
    final server = FakeAuthServer._(await ServerSocket.bind('127.0.0.1', 0), SshKeyCodec.decode(key.privatePem).first);
    server._server.listen((socket) {
      server.connections++;
      server._sockets.add(socket);
      socket.done.ignore();
      _Session(server, socket).run().whenComplete(socket.destroy).ignore();
    });
    return server;
  }

  Future<void> close() async {
    for (final s in _sockets) {
      s.destroy();
    }
    await _server.close();
  }
}

class _Session {
  _Session(this.server, this.socket) : reader = HandshakeReader(socket, peer: 'client');
  final FakeAuthServer server;
  final Socket socket;
  final HandshakeReader reader;

  static const _version = 'SSH-2.0-FakeAuth';
  int _sent = 0;
  int _received = 0;
  _Direction? _in;
  _Direction? _out;

  Future<void> run() async {
    socket.add(ascii.encode('$_version\r\n'));
    final line = <int>[];
    while (line.lastOrNull != 10) {
      line.addAll(await reader.read(1));
    }
    final clientVersion = ascii.decode(line).trimRight();
    await _keyExchange(clientVersion);

    final service = SSHMessageReader(await _receive())..skip(1);
    _send((w) => w..writeUint8(6), string: service.readUtf8());
    await _signIn();
    // Signed in: refuse every global request (keep-alive), ignore the rest.
    while (true) {
      final message = await _receive();
      if (message[0] == 80) _send((w) => w..writeUint8(82));
    }
  }

  Future<void> _keyExchange(String clientVersion) async {
    final mine = SSH_Message_KexInit(
      kexAlgorithms: ['curve25519-sha256'],
      serverHostKeyAlgorithms: ['ssh-ed25519'],
      encryptionClientToServer: ['aes256-ctr'],
      encryptionServerToClient: ['aes256-ctr'],
      macClientToServer: ['hmac-sha2-256'],
      macServerToClient: ['hmac-sha2-256'],
      compressionClientToServer: ['none'],
      compressionServerToClient: ['none'],
      firstKexPacketFollows: false,
    ).encode();
    _sendRaw(mine);
    final theirs = await _receive();
    final clientKey = (SSHMessageReader(await _receive())..skip(1)).readString();
    final kex = SSHKexX25519();
    final secret = kex.computeSecret(clientKey);
    final hostKey = server._hostKey.toPublicKey().encode();

    final hash = _sha256(
      (SSHMessageWriter()
            ..writeUtf8(clientVersion)
            ..writeUtf8(_version)
            ..writeString(theirs)
            ..writeString(mine)
            ..writeString(hostKey)
            ..writeString(clientKey)
            ..writeString(kex.publicKey)
            ..writeMpint(secret))
          .takeBytes(),
    );
    _sendRaw(
      (SSHMessageWriter()
            ..writeUint8(31)
            ..writeString(hostKey)
            ..writeString(kex.publicKey)
            ..writeString(server._hostKey.sign(hash).encode()))
          .takeBytes(),
    );
    _send((w) => w..writeUint8(21));

    Uint8List derive(String letter) => _sha256(
      (SSHMessageWriter()
            ..writeMpint(secret)
            ..writeBytes(hash)
            ..writeUint8(letter.codeUnitAt(0))
            ..writeBytes(hash))
          .takeBytes(),
    );
    _out = _Direction(derive('D'), derive('B'), derive('F'));
    while ((await _receive())[0] != 21) {}
    _in = _Direction(derive('C'), derive('A'), derive('E'));
  }

  Future<void> _signIn() async {
    var step = 0;
    void verdict(bool ok) {
      if (ok && ++step == server.steps.length) return _send((w) => w..writeUint8(52));
      _sendRaw(
        (SSHMessageWriter()
              ..writeUint8(51)
              ..writeNameList(server.steps[step].toList())
              ..writeBool(ok))
            .takeBytes(),
      );
    }

    while (step < server.steps.length) {
      final message = SSHMessageReader(await _receive());
      if (message.readUint8() != 50) continue;
      message
        ..readUtf8()
        ..readUtf8();
      final method = message.readUtf8();
      final offered = server.steps[step].contains(method);
      switch (method) {
        case 'publickey' when offered:
          final signed = message.readBool();
          final algorithm = message.readUtf8();
          final blob = message.readString();
          if (!server.acceptKey) {
            verdict(false);
          } else if (signed) {
            server.events.add('publickey');
            verdict(true);
          } else {
            _sendRaw(
              (SSHMessageWriter()
                    ..writeUint8(60)
                    ..writeUtf8(algorithm)
                    ..writeString(blob))
                  .takeBytes(),
            );
          }
        case 'password' when offered:
          message.readBool();
          final password = message.readUtf8();
          server.events.add('password:$password');
          verdict(password == server.password);
        case 'keyboard-interactive' when offered:
          server.events.add('keyboard-interactive');
          verdict(await _ask());
        default:
          verdict(false);
      }
    }
  }

  Future<bool> _ask() async {
    var ok = true;
    for (final q in server.questions) {
      _sendRaw(
        (SSHMessageWriter()
              ..writeUint8(60)
              ..writeUtf8('')
              ..writeUtf8('')
              ..writeUtf8('')
              ..writeUint32(1)
              ..writeUtf8(q.prompt)
              ..writeBool(q.echo))
            .takeBytes(),
      );
      final reply = SSHMessageReader(await _receive());
      if (reply.readUint8() != 61) return false;
      reply.readUint32();
      final answer = reply.readUtf8();
      server.events.add('answer:$answer');
      ok = ok && answer == q.answer;
    }
    return ok;
  }

  void _send(SSHMessageWriter Function(SSHMessageWriter) build, {String? string}) {
    final w = build(SSHMessageWriter());
    if (string != null) w.writeUtf8(string);
    _sendRaw(w.takeBytes());
  }

  void _sendRaw(Uint8List payload) {
    final out = _out;
    const block = 16;
    var padding = block - (payload.length + 5) % block;
    if (padding < 4) padding += block;
    final packet = Uint8List(5 + payload.length + padding);
    ByteData.sublistView(packet).setUint32(0, packet.length - 4);
    packet[4] = padding;
    packet.setAll(5, payload);
    final mac = out?.mac(_sent, packet);
    _sent++;
    socket.add(out == null ? packet : out.cipher(packet));
    if (mac != null) socket.add(mac);
  }

  Future<Uint8List> _receive() async {
    while (true) {
      final incoming = _in;
      var head = await reader.read(incoming == null ? 8 : 16);
      if (incoming != null) head = incoming.cipher(head);
      final length = ByteData.sublistView(head).getUint32(0);
      var rest = await reader.read(length + 4 - head.length);
      if (incoming != null) rest = incoming.cipher(rest);
      final packet = Uint8List.fromList([...head, ...rest]);
      if (incoming != null) {
        final mac = await reader.read(32);
        if (base64.encode(mac) != base64.encode(incoming.mac(_received, packet))) throw StateError('bad MAC');
      }
      _received++;
      final payload = Uint8List.sublistView(packet, 5, packet.length - packet[4]);
      // Ignore, debug and extension info can come at any time.
      if (!const {2, 4, 7}.contains(payload[0])) return payload;
    }
  }

  static Uint8List _sha256(Uint8List data) => pc.SHA256Digest().process(data);
}

/// Cipher and MAC of one direction.
class _Direction {
  _Direction(Uint8List key, Uint8List iv, this._macKey)
    : _ctr = pc.CTRStreamCipher(pc.AESEngine())
        ..init(true, pc.ParametersWithIV(pc.KeyParameter(key), Uint8List.sublistView(iv, 0, 16)));

  final pc.CTRStreamCipher _ctr;
  final Uint8List _macKey;

  Uint8List cipher(Uint8List data) => _ctr.process(data);

  Uint8List mac(int sequence, Uint8List packet) {
    final hmac = pc.HMac(pc.SHA256Digest(), 64)..init(pc.KeyParameter(_macKey));
    final number = Uint8List(4);
    ByteData.sublistView(number).setUint32(0, sequence);
    return hmac.process(Uint8List.fromList([...number, ...packet]));
  }
}
