import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';

import 'test_helpers.dart';

/// Makes [logger] — a mock — record everything it is asked to show, in
/// order, one entry per call: `<channel>: <text>`.
///
/// The channels are `info`, `err`, `warn`, `detail` and `success`, and
/// for a spinner `progress` (its title), `complete` and `fail`. `detail`
/// is recorded although a real run only prints it with `--verbose`.
List<String> recordOutput(Logger logger) {
  final shown = <String>[];
  void record(String channel, Invocation invocation) {
    final arguments = invocation.positionalArguments;
    shown.add('$channel: ${arguments.isEmpty ? '' : arguments.first}');
  }

  final progress = MockProgress();
  when(() => logger.progress(any())).thenAnswer((invocation) {
    record('progress', invocation);
    return progress;
  });
  when(() => progress.complete(any())).thenAnswer((invocation) {
    record('complete', invocation);
  });
  when(() => progress.fail(any())).thenAnswer((invocation) {
    record('fail', invocation);
  });
  when(() => logger.info(any())).thenAnswer((invocation) {
    record('info', invocation);
  });
  when(() => logger.err(any())).thenAnswer((invocation) {
    record('err', invocation);
  });
  when(() => logger.warn(any())).thenAnswer((invocation) {
    record('warn', invocation);
  });
  when(() => logger.detail(any())).thenAnswer((invocation) {
    record('detail', invocation);
  });
  when(() => logger.success(any())).thenAnswer((invocation) {
    record('success', invocation);
  });
  return shown;
}
