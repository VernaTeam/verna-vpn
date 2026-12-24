import 'package:flutter_test/flutter_test.dart';
import 'package:verna_vpn/features/configs/domain/vpn_config.dart';
import 'package:verna_vpn/features/tunnel/data/candidate_selector.dart';

VpnConfig cfg(VpnConfigType type, String content) => VpnConfig(
      id: content,
      type: type,
      kind: VpnConfigKind.text,
      content: content,
      country: 'DE',
      flag: '',
      countryCode: 'DE',
    );

bool plain(String uri, [VpnConfigType type = VpnConfigType.vless]) =>
    CandidateSelector.isPlainHttpVless(cfg(type, uri));

void main() {
  group('plain-HTTP vless is recognised', () {
    test('security=none websocket on port 80', () {
      expect(plain('vless://u@cdn.example.com:80?security=none&type=ws#a'),
          isTrue);
    });

    test('no security parameter at all counts as none', () {
      expect(plain('vless://u@1.2.3.4:8080?type=ws&path=%2F#b'), isTrue);
      expect(plain('vless://u@1.2.3.4:2052#c'), isTrue);
    });

    test('every Cloudflare plain-HTTP port', () {
      for (final port in [80, 8080, 8880, 2052, 2082, 2086, 2095]) {
        expect(plain('vless://u@h:$port?type=ws'), isTrue, reason: '$port');
      }
    });
  });

  group('everything else keeps its place', () {
    test('TLS or REALITY, even on an HTTP port', () {
      expect(plain('vless://u@h:80?security=tls&type=ws'), isFalse);
      expect(plain('vless://u@h:8080?security=reality&type=tcp'), isFalse);
      expect(plain('vless://u@h:80?security=TLS'), isFalse);
    });

    test('vless without security on a TLS port', () {
      expect(plain('vless://u@h:443?security=none&type=ws'), isFalse);
      expect(plain('vless://u@h:2053?type=ws'), isFalse);
    });

    test('other protocols on port 80', () {
      expect(plain('trojan://p@h:80?security=none', VpnConfigType.trojan),
          isFalse);
      expect(plain('ss://YWVzLTI1Ni1nY206cA@h:80', VpnConfigType.ss), isFalse);
    });

    test('an unreadable config is not judged', () {
      expect(plain('vless://garbage'), isFalse);
      expect(
          CandidateSelector.isPlainHttpVless(const VpnConfig(
            id: 'x',
            type: VpnConfigType.vless,
            kind: VpnConfigKind.file,
            country: 'DE',
            flag: '',
            countryCode: 'DE',
          )),
          isFalse);
    });
  });
}
