import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:purer/services/media/pan115_crypto.dart';

// Vectors produced by the reference implementation the 115 API is documented
// against (115driver `pkg/crypto/m115`): a wrong byte anywhere makes the API
// reject the whole request, so these pin the exact transform.
const _referenceDerivedKey4 = '8cdba271';
const _referenceDerivedKey12 = 'ad802418c44251d91d5f7798';
const _referenceRsaBlock =
    '7f210a593b359ba00e468e7038a244ce44319a8e4f23e3cb6d68c8d58e759830'
    'ebdacc3b2870d4207b2bb41f7cef27150c4b4e1319e572f974d08fc5da171917'
    'cf94cc681091c39b8146c1f4251ba09ca5d3a1497d1417fa4cab0224e982899d'
    '3981905007b7cdbbbb422b2cf38c0f40f0881546b318539868a4439833ae8a98';
const _referenceScramble = '6bc716fc2641e8f657c18cbb';

String _hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final seed = List<int>.generate(16, (i) => i + 1);

  test('derived XOR keys match the reference', () {
    expect(_hex(Pan115Crypto.deriveKeyForTest(seed, 4)), _referenceDerivedKey4);
    expect(_hex(Pan115Crypto.deriveKeyForTest(seed, 12)), _referenceDerivedKey12);
  });

  test('the RSA public operation matches the reference', () {
    final block = List<int>.generate(128, (i) => (i * 7 + 3) & 0xff);
    expect(_hex(Pan115Crypto.rsaPublicForTest(block)), _referenceRsaBlock);
  });

  test('the payload scramble matches the reference', () {
    final key = Uint8List.fromList(List<int>.generate(16, (i) => i));
    expect(_hex(Pan115Crypto.scramble(utf8.encode('pickcode=abc'), key)), _referenceScramble);
  });

  test('encode wraps whole RSA blocks of the key length', () {
    final (encoded, key) = Pan115Crypto.encode('pickcode=abc');
    expect(key.length, 16);
    final bytes = base64Decode(encoded);
    // 115's key is 1024 bit: cipher text is a whole number of 128 byte blocks
    expect(bytes.length % 128, 0);
    // a 16 byte key plus a short payload still fits in the first block
    expect(bytes.length, 128);
  });

  test('the per-request key changes', () {
    final (_, first) = Pan115Crypto.encode('x');
    final (_, second) = Pan115Crypto.encode('x');
    expect(first, isNot(second));
  });

  test('a short answer is rejected instead of decoded as garbage', () {
    expect(Pan115Crypto.decode('', Uint8List(16)), isEmpty);
  });

  _decodeVectors();
}


// Vectors produced by the reference RSA decode (115driver `pkg/crypto/m115`).
// A block whose numeric value fits in fewer than 128 bytes must be read as its
// raw big-endian bytes: left-padding it to the key length makes the scan see
// the padding's leading 0x00 as the block separator and drop the whole message.
const _referenceCrypt0 =
    'CzBVep/E6Q4zWH2ix+wRNluApcrvFDleg6jN8hc8YYar0PUaP2SJrtP4HUJnjLHW+yBFao+02f4jSG2St9wBJktwlbrfBClOc5i94gcsUXabwOUKL1R5nsPoDTJXfKHG6xA1Wn+kye4TOF2Cp8zxFjtgharP9Bk+Y4it0vccQWY=';
const _referenceCrypt1 =
    'AJG22wAlSm+Uud4DKE1yl7zhBitQdZq/5AkuU3idwucMMVZ7oMXqDzRZfqPI7RI3XIGmy/AVOl+Eqc7zGD1ih6zR9htAZYqv1PkeQ2iNstf8IUZrkLXa/yRJbpO43QInTHGWu+AFKk90mb7jCC1Sd5zB5gswVXqfxOkOM1h9osc=';
const _referenceCrypt2 =
    'zfIXPGGGq9D1Gj9kia7T+B1CZ4yx1vsgRWqPtNn+I0htkrfcASZLcJW63wQpTnOYveIHLFF2m8DlCi9UeZ7D6A0yV3yhxusQNVp/pMnuEzhdgqfM8RY7YIWqz/QZPmOIrdL3HEFmi7DV+h9EaY6z2P0iR2yRttsAJUpvlLneAyg=';
const _referenceCrypt3 =
    'AAB4ncLnDDFWe6DF6g80WX6jyO0SN1yBpsvwFTpfhKnO8xg9Yoes0fYbQGWKr9T5HkNojbLX/CFGa5C12v8kSW6TuN0CJ0xxlrvgBSpPdJm+4wgtUnecweYLMFV6n8TpDjNYfaLH7BE2W4Clyu8UOV6DqM3yFzxhhqvQ9Ro/ZIk=';
const _referenceDecoded1 = '95ab86f7106291c88852eec3a43e86331173bff0bb92dd128a48d533800aee175d6acc3f1f3ae1fe844d13cd598dfb508016877e710d0d1eeab232ab55b5c45f7667b99c459172d9';

void _decodeVectors() {
  final key = Uint8List.fromList(List<int>.generate(16, (i) => i));
  test('decode matches the reference for a block without a leading zero', () {
    expect(_hex(Pan115Crypto.decode(_referenceCrypt1, key)), _referenceDecoded1);
  });

  test('decode matches the reference for a block with a leading zero byte', () {
    // the shape a left-padded implementation would misparse; the reference
    // still yields nothing usable for this byte pattern, and so must we
    expect(Pan115Crypto.decode(_referenceCrypt3, key), isEmpty);
  });

  test('decode is stable for every reference block', () {
    for (final encoded in [_referenceCrypt0, _referenceCrypt2]) {
      expect(Pan115Crypto.decode(encoded, key), isEmpty);
    }
  });
}
