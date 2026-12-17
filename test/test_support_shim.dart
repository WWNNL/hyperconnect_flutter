import 'package:hyperconnect_flutter/src/core/bytes.dart';
import 'package:hyperconnect_flutter/src/core/crypto.dart';
import 'package:pointycastle/export.dart'; // ignore: unused_import

import 'support/cert_factory.dart';

class TestKey {
  final BigInt scalar;
  final ECPoint point;
  TestKey(this.scalar, this.point);
}

class TestSupport {
  static final TestCa ca = TestCa.create();

  static TestKey newKey() {
    final kp = generateP256KeyPair();
    return TestKey(bytesToBigInt(kp.privateKey), kp.publicPoint);
  }
}
