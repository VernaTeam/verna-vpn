import 'package:flutter_test/flutter_test.dart';
import 'package:verna_vpn/features/configs/domain/vpn_config.dart';
import 'package:verna_vpn/features/subscriptions/presentation/source_switches_provider.dart';

VpnConfig row(String id, {int? list}) => VpnConfig(
      id: id,
      type: VpnConfigType.vless,
      kind: VpnConfigKind.text,
      content: 'vless://x@h:443',
      country: '',
      flag: '',
      countryCode: '',
      builtInSubId: list,
    );

bool allowed(VpnConfig c,
        {bool poolOn = true,
        Set<int> listsOff = const {},
        Set<String> userOff = const {}}) =>
    sourceAllowed(c, poolOn: poolOn, listsOff: listsOff, userOff: userOff);

void main() {
  test('everything is on by default', () {
    expect(allowed(row('p1')), isTrue);
    expect(allowed(row('b1', list: 3)), isTrue);
    expect(allowed(row('sub:abc:1234')), isTrue);
  });

  test('the main pool switch drops only pool rows', () {
    expect(allowed(row('p1'), poolOn: false), isFalse);
    expect(allowed(row('b1', list: 3), poolOn: false), isTrue);
    expect(allowed(row('sub:abc:1234'), poolOn: false), isTrue);
  });

  test('a list switch drops only that list', () {
    expect(allowed(row('b1', list: 3), listsOff: {3}), isFalse);
    expect(allowed(row('b2', list: 4), listsOff: {3}), isTrue);
    expect(allowed(row('p1'), listsOff: {3}), isTrue);
  });

  test("a personal subscription's switch drops only its rows", () {
    expect(allowed(row('sub:abc:1234'), userOff: {'abc'}), isFalse);
    expect(allowed(row('sub:def:1234'), userOff: {'abc'}), isTrue);
  });
}
