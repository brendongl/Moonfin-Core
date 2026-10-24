import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/ui/navigation/destinations.dart';

/// Fleet 1.2.1: hardware BACK on the sign-in, Quick Connect and "Who's
/// watching" screens offered "Exit Moonfin?". BACK now walks the same chain as
/// the on-screen Back buttons and only the root offers exit.
void main() {
  String? back(String location) =>
      Destinations.authBackTarget(Uri.parse(location));

  const id = '51901ff1-a001-4000-8000-000000000002';

  test('sign-in (and its Quick Connect tab) goes back to Who\'s watching', () {
    expect(back('/login?serverId=$id'), '/server?serverId=$id');
    expect(
      back('/login?serverId=$id&username=SipflixTester'),
      '/server?serverId=$id',
    );
  });

  test('sign-in for a server with no user list goes to the server list', () {
    expect(back('/login?serverId=$id&noUsers=true'), Destinations.serverSelect);
    expect(back('/login'), Destinations.serverSelect);
  });

  test('Who\'s watching goes back to the server list', () {
    expect(back('/server?serverId=$id'), Destinations.serverSelect);
  });

  test('phone sign-in goes back to the sign-in screen it came from', () {
    expect(back('/qr-login?serverId=$id'), '/login?serverId=$id');
    expect(back('/qr-login?serverId=$id&reprobe=1'), '/login?serverId=$id');
    expect(back('/qr-login'), Destinations.serverSelect);
  });

  test('a sign-in opened from Switch server goes back to the session', () {
    expect(back('/login?serverId=$id&noUsers=true&switch=1'), Destinations.home);
    expect(back('/qr-login?serverId=$id&switch=1'), Destinations.home);
  });

  test('the server list and startup are roots, so BACK there may exit', () {
    expect(back(Destinations.serverSelect), isNull);
    expect(back(Destinations.startup), isNull);
  });

  test('screens outside sign-in are not affected', () {
    expect(back(Destinations.home), isNull);
    expect(back('/settings'), isNull);
  });
}
