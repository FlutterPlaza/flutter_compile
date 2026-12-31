import 'package:flutter_compile/src/commands/codepush_commands/_codepush_login.dart';
import 'package:test/test.dart';

/// The browser sign-in waits between two polls for as long as the
/// server's answer says. That number comes from outside, so it is held
/// to a range in which the wait both starts and ends.
void main() {
  const fromServer = <(Object?, int)>[
    // In range: used as given.
    (1, 1),
    (2, 2),
    (5, 5),
    (60, 60),
    // Too small: one second. Zero cannot be waited in turns, and a
    // negative value would end the wait before the first poll.
    (0, 1),
    (-1, 1),
    (-5, 1),
    (0.2, 1),
    (double.negativeInfinity, 1),
    // Too large: a minute, so the five minutes still hold five polls.
    (61, 60),
    (86400, 60),
    (9007199254740993, 60),
    (double.infinity, 60),
    // A fraction is cut to whole seconds.
    (2.9, 2),
    // Missing or not a number: the default.
    (null, 2),
    ('5', 2),
    (true, 2),
    (double.nan, 2),
  ];

  for (final (value, seconds) in fromServer) {
    test('an interval of $value means $seconds s between polls', () {
      expect(CodePushLoginSubCommand.pollSeconds(value), seconds);
    });
  }

  test('the default is two seconds', () {
    expect(CodePushLoginSubCommand.defaultPollSeconds, 2);
  });
}
