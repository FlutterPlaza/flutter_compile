import 'package:flutter_compile/src/shared/codepush_server_url.dart';
import 'package:flutter_compile/src/shared/constants.dart';
import 'package:test/test.dart';

void main() {
  const hosted = Constants.codePushDefaultServer;

  group('checkServerUrl', () {
    // What is given -> the form the commands use.
    const usable = <String, String>{
      'https://api.codepush.flutterplaza.com':
          'https://api.codepush.flutterplaza.com',
      'https://api.codepush.flutterplaza.com/':
          'https://api.codepush.flutterplaza.com',
      'https://api.codepush.flutterplaza.com///':
          'https://api.codepush.flutterplaza.com',
      '  https://api.codepush.flutterplaza.com/\t':
          'https://api.codepush.flutterplaza.com',
      'HTTPS://API.CodePush.FlutterPlaza.com':
          'https://api.codepush.flutterplaza.com',
      'https://api.codepush.flutterplaza.com:443':
          'https://api.codepush.flutterplaza.com',
      'http://localhost:8090': 'http://localhost:8090',
      'HTTP://LOCALHOST:8090/': 'http://localhost:8090',
      'http://localhost:80': 'http://localhost',
      'http://127.0.0.1:8080/base/': 'http://127.0.0.1:8080/base',
      'http://[::1]:8090/': 'http://[::1]:8090',
      'https://push.example.invalid:8443/a/b//':
          'https://push.example.invalid:8443/a/b',
      'https://name:word@push.example.invalid/':
          'https://name:word@push.example.invalid',
    };

    usable.forEach((given, address) {
      test('"$given" is used as $address', () {
        expect(checkServerUrl(given), (address, null));
        expect(normalizeServerUrl(given), address);
        expect(serverUrlRefusal(given), isNull);
        expect(
          serverEndpoint(given, '/api/v1/account').toString(),
          '$address/api/v1/account',
        );
      });
    });

    test('the form it gives is one it leaves alone', () {
      for (final address in usable.values) {
        expect(checkServerUrl(address), (address, null), reason: address);
      }
    });

    // What is given -> what is wrong with it.
    const unusable = <String, String>{
      '': 'it is empty',
      '   ': 'it is empty',
      'localhost:8090': 'it must start with http:// or https://',
      'api.codepush.flutterplaza.com': 'it must start with http:// or https://',
      '//push.example.invalid': 'it must start with http:// or https://',
      'ftp://push.example.invalid': 'it must start with http:// or https://',
      'file:///tmp/server': 'it must start with http:// or https://',
      'http://': 'it has no host name',
      'https:///api': 'it has no host name',
      'http:/localhost:8090': 'it has no host name',
      'http://push example.invalid': 'it contains white space',
      'http://localhost:8090 extra': 'it contains white space',
      'http://localhost:notaport': 'it is not a valid URL',
      'http://localhost:8090?key=1':
          'it must not contain "?" or "#" (what follows them is not shown '
              'here)',
      'http://localhost:8090/#top':
          'it must not contain "?" or "#" (what follows them is not shown '
              'here)',
    };

    unusable.forEach((given, problem) {
      test('"$given" is refused: $problem', () {
        expect(checkServerUrl(given), (null, problem));
        // Left as it was, apart from the surrounding blanks: never
        // turned into a different server.
        expect(normalizeServerUrl(given), given.trim());
        expect(serverUrlRefusal(given), contains('cannot be used: $problem.'));
        expect(
          () => serverEndpoint(given, '/api/v1/account'),
          throwsA(
            isA<UnusableServerUrl>()
                .having((e) => e.problem, 'problem', problem)
                .having((e) => e.serverUrl, 'serverUrl', given),
          ),
        );
      });
    });
  });

  group('serverEndpoint', () {
    test('keeps the query of the path it is given', () {
      expect(
        serverEndpoint(
          'http://localhost:8090/',
          '/api/v1/releases?app_id=app-1',
        ).toString(),
        'http://localhost:8090/api/v1/releases?app_id=app-1',
      );
    });

    test('puts the path after a base path', () {
      expect(
        serverEndpoint('http://localhost:8090/base/', '/api/v1/apps')
            .toString(),
        'http://localhost:8090/base/api/v1/apps',
      );
    });
  });

  group('serverUrlRefusal', () {
    test('names the address, what is wrong, and a full address', () {
      expect(
        serverUrlRefusal('localhost:8090'),
        'The code push server address "localhost:8090" cannot be used: it '
        'must start with http:// or https://. Give the full address, for '
        'example https://api.codepush.flutterplaza.com (the default).',
      );
    });

    test('has nothing to quote for an empty value', () {
      expect(
        serverUrlRefusal(' '),
        'The code push server address cannot be used: it is empty. Give '
        'the full address, for example '
        'https://api.codepush.flutterplaza.com (the default).',
      );
    });

    test('never repeats credentials or a query that were typed into it', () {
      for (final given in [
        'http://name-marker:word-marker@localhost:8090?key=query-marker',
        'name-marker:word-marker@localhost:8090',
        'localhost:8090?key=query-marker#frag-marker',
        'ftp://name-marker:word-marker@push.example.invalid/#frag-marker',
      ]) {
        final refusal = serverUrlRefusal(given)!;
        expect(refusal, isNot(contains('marker')), reason: given);
        expect(
          refusal,
          anyOf(
              contains('"http://localhost:8090"'),
              contains('"localhost:8090"'),
              contains('"ftp://push.example.invalid/"')),
          reason: given,
        );
      }
    });
  });

  group('UnusableServerUrl', () {
    const error = UnusableServerUrl(
      'name-marker:word-marker@localhost:8090',
      'it must start with http:// or https://',
    );

    test('says what is wrong, then how to replace the address', () {
      expect(error.lines, [
        'The code push server address "localhost:8090" cannot be used: it '
            'must start with http:// or https://.',
        'Save a full address, for example '
            'https://api.codepush.flutterplaza.com (the default), with "fcp '
            'config set codepush_server <url>" or "fcp codepush login '
            '--server <url>".',
      ]);
    });

    test('prints as those sentences, for a caller that prints the error', () {
      expect('$error', error.lines.join(' '));
      expect('$error', isNot(contains('marker')));
      expect('$error', isNot(contains('Exception')));
    });
  });

  group('displayServerUrl', () {
    test('leaves a plain address as it was typed', () {
      expect(displayServerUrl(hosted), hosted);
      expect(
        displayServerUrl('http://localhost:8090'),
        'http://localhost:8090',
      );
      expect(displayServerUrl('  http://[::1]:8090  '), 'http://[::1]:8090');
      expect(
        displayServerUrl('https://push.example.invalid/base/'),
        'https://push.example.invalid/base/',
      );
    });

    test('drops user name, password, query and fragment', () {
      expect(
        displayServerUrl('https://u:p@push.example.invalid/base?x=1#frag'),
        'https://push.example.invalid/base',
      );
      expect(
        displayServerUrl('http://u:p@[::1]:8090'),
        'http://[::1]:8090',
      );
    });

    test('drops them even from a value that is not a usable URL', () {
      expect(displayServerUrl('//u:p@'), '//');
      expect(displayServerUrl('localhost:8090'), 'localhost:8090');
      expect(displayServerUrl('u:p@localhost:8090'), 'localhost:8090');
      expect(displayServerUrl('http:/u:p@localhost'), 'http:/localhost');
      expect(displayServerUrl('localhost:8090?key=1#frag'), 'localhost:8090');
      expect(displayServerUrl('localhost:8090/a@b'), 'localhost:8090/a@b');
    });
  });
}
