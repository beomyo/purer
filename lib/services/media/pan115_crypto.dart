import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'dart:math';
import 'dart:typed_data';

// The obfuscation 115 puts in front of its download API (`proapi.115.com`):
// the request payload is scrambled with a random 16 byte key and RSA-"encrypted"
// with 115's public key; the answer is decoded the same way. Ported from the
// reference client (115driver `pkg/crypto/m115`), including its non-standard
// PKCS#1 padding, because the server validates the exact bytes.
class Pan115Crypto {
  static final BigInt _n = BigInt.parse(
    '8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021'
    '36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633'
    '8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1'
    '0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683',
    radix: 16,
  );
  static final BigInt _e = BigInt.parse('10001', radix: 16);
  static final int _keyLength = (_n.bitLength + 7) ~/ 8;

  static const List<int> _xorKeySeed = [
    0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a, 0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8, //
    0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4, 0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
    0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86, 0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
    0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd, 0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
    0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e, 0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
    0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34, 0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
    0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59, 0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
    0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77, 0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
    0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b, 0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5,
  ];

  static const List<int> _xorClientKey = [0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46];

  static final Random _random = Random.secure();

  static Uint8List randomKey() {
    final key = Uint8List(16);
    for (var i = 0; i < key.length; i++) {
      key[i] = _random.nextInt(256);
    }
    return key;
  }

  static Uint8List _deriveKey(List<int> seed, int size) {
    final key = Uint8List(size);
    for (var i = 0; i < size; i++) {
      key[i] = (seed[i] + _xorKeySeed[size * i]) & 0xff;
      key[i] ^= _xorKeySeed[size * (size - i - 1)];
    }
    return key;
  }

  static void _xorInPlace(Uint8List data, List<int> key) {
    final mod = data.length % 4;
    for (var i = 0; i < mod; i++) {
      data[i] ^= key[i % key.length];
    }
    for (var i = mod; i < data.length; i++) {
      data[i] ^= key[(i - mod) % key.length];
    }
  }

  static void _reverseInPlace(Uint8List data) {
    for (var i = 0, j = data.length - 1; i < j; i++, j--) {
      final tmp = data[i];
      data[i] = data[j];
      data[j] = tmp;
    }
  }

  // `RSA` with the variant padding of the reference client, applied in blocks
  static Uint8List _rsaEncrypt(Uint8List input) {
    final output = BytesBuilder(copy: false);
    var offset = 0;
    while (offset < input.length) {
      final sliceSize = min(_keyLength - 11, input.length - offset);
      final slice = input.sublist(offset, offset + sliceSize);
      final padSize = _keyLength - slice.length - 3;
      final buffer = Uint8List(_keyLength);
      buffer[0] = 0;
      buffer[1] = 2;
      for (var i = 0; i < padSize; i++) {
        buffer[2 + i] = _random.nextInt(256) % 0xff + 0x01;
      }
      buffer[padSize + 2] = 0;
      buffer.setRange(padSize + 3, _keyLength, slice);
      final result = _bigIntOf(buffer).modPow(_e, _n);
      output.add(_bytesOf(result, _keyLength));
      offset += sliceSize;
    }
    return output.takeBytes();
  }

  // the same exponentiation again, then everything after the first zero byte
  //
  // The result must NOT be left-padded to the key length: the block is
  // `0x00 0x02 pad 0x00 message`, and when the exponentiation yields fewer
  // than 128 bytes (roughly half the time) a padded copy starts with that
  // first `0x00`, which the scan would take for the separator and drop the
  // whole message. The reference reads the raw big-endian bytes.
  static Uint8List _rsaDecrypt(Uint8List input) {
    final output = BytesBuilder(copy: false);
    var offset = 0;
    while (offset < input.length) {
      final sliceSize = min(_keyLength, input.length - offset);
      final slice = input.sublist(offset, offset + sliceSize);
      final bytes = _unpaddedBytes(_bigIntOf(slice).modPow(_e, _n).toRadixString(16));
      for (var i = 1; i < bytes.length; i++) {
        if (bytes[i] == 0) {
          output.add(bytes.sublist(i + 1));
          break;
        }
      }
      offset += sliceSize;
    }
    return output.takeBytes();
  }

  // big-endian bytes of a hex string, without left padding
  static Uint8List _unpaddedBytes(String hex) {
    final normalized = hex.length.isOdd ? '0$hex' : hex;
    return Uint8List.fromList([for (var i = 0; i < normalized.length; i += 2) int.parse(normalized.substring(i, i + 2), radix: 16)]);
  }

  static BigInt _bigIntOf(Uint8List bytes) => bytes.isEmpty ? BigInt.zero : BigInt.parse(_toHex(bytes), radix: 16);

  static String _toHex(List<int> bytes) {
    final buffer = StringBuffer();
    for (final b in bytes) {
      buffer.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  // big endian, left padded (or truncated) to `length`
  static Uint8List _bytesOf(BigInt value, int length) {
    var hex = value.toRadixString(16);
    if (hex.length.isOdd) hex = '0$hex';
    final bytes = Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
    if (bytes.length >= length) return bytes.sublist(bytes.length - length);
    final padded = Uint8List(length);
    padded.setRange(length - bytes.length, length, bytes);
    return padded;
  }

  // Encodes a request payload. The returned key is the per-request one the
  // answer must be decoded with.
  static (String, Uint8List) encode(String payload) {
    final key = randomKey();
    final (encoded, _) = _seal(payload, key);
    return (encoded, key);
  }

  // like `encode`, but with a caller supplied key: the tests use it to pin the
  // output against the reference implementation
  @visibleForTesting
  static (String, Uint8List) sealForTest(String payload, Uint8List key) => _seal(payload, key);

  static (String, Uint8List) _seal(String payload, Uint8List key) {
    final body = scramble(utf8.encode(payload), key);
    final buffer = Uint8List.fromList([...key, ...body]);
    return (base64Encode(_rsaEncrypt(buffer)), key);
  }

  // the XOR/reverse/XOR step that hides the payload before RSA
  @visibleForTesting
  static Uint8List scramble(List<int> payload, Uint8List key) {
    final body = Uint8List.fromList(payload);
    _xorInPlace(body, _deriveKey(key, 4));
    _reverseInPlace(body);
    _xorInPlace(body, _xorClientKey);
    return body;
  }

  // the public exponentiation, exposed so the tests can compare it with the
  // reference implementation byte for byte
  @visibleForTesting
  static Uint8List rsaPublicForTest(List<int> block) {
    final bytes = Uint8List.fromList(block);
    return _bytesOf(_bigIntOf(bytes).modPow(_e, _n), _keyLength);
  }

  @visibleForTesting
  static Uint8List deriveKeyForTest(List<int> seed, int size) => _deriveKey(seed, size);

  // Decodes an answer produced for the request whose key is `key`, exactly as
  // the reference does: the first 16 plaintext bytes are the server's key, the
  // rest is the scrambled payload.
  static Uint8List decode(String encoded, Uint8List key) {
    final data = _rsaDecrypt(base64Decode(encoded.replaceAll(RegExp(r'\s'), '')));
    if (data.length < 16) return Uint8List(0);
    final output = Uint8List.fromList(data.sublist(16));
    _xorInPlace(output, _deriveKey(data.sublist(0, 16), 12));
    _reverseInPlace(output);
    _xorInPlace(output, _deriveKey(key, 4));
    return output;
  }

}
