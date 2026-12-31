import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A server address on this machine that nothing is listening on.
///
/// Port 1 rather than a port that was free a moment ago: test files run
/// side by side and bind ports as they go, so a number taken from the
/// range ports are handed out from can belong to another test's server
/// by the time it is used.
const unreachableLoopbackServer = 'http://127.0.0.1:1';

/// Fails every connection attempt with [error] before anything leaves
/// this machine, and records where each attempt was headed.
///
/// Use with [HttpOverrides.runWithHttpOverrides]: the failure is raised
/// where the client decides how to connect, so no name is looked up and
/// no socket is opened — which is what makes it safe to run a command
/// that is about to contact a real server.
class FailingNetwork extends HttpOverrides {
  FailingNetwork(this.error);

  final Exception error;

  /// `scheme://host[:port]/path` of every attempt, in order.
  final attempts = <String>[];

  /// Every client the code under test created, in order.
  final clients = <HttpClient>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context)
      ..findProxy = (uri) {
        attempts.add('${uri.origin}${uri.path}');
        throw error;
      };
    clients.add(client);
    return client;
  }
}

/// A loopback stand-in for a code push server that works on the bytes
/// of each connection. That lets it do the two things a stand-in built
/// on [HttpServer] cannot: record every request line exactly as it was
/// written — `GET //api/v1/account` stays that — and hang up without
/// answering once a request has arrived in full.
class WireServer {
  WireServer._(this._server, this._answer);

  /// A server that gives every request [answer]'s response. [answer]
  /// receives the request line without the protocol version, for
  /// example `POST /api/v1/apps`. Where it returns null the server
  /// hangs up on that request instead, as [hangingUp] does on all.
  static Future<WireServer> answering(
    WireAnswer? Function(String request) answer,
  ) =>
      _start(answer);

  /// A server that reads each request to its end and then closes the
  /// connection without a word: what a proxy cutting the connection, or
  /// a network that drops, looks like to a client whose request did
  /// arrive.
  static Future<WireServer> hangingUp() => _start(null);

  static Future<WireServer> _start(
    WireAnswer? Function(String request)? answer,
  ) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final wire = WireServer._(server, answer);
    server.listen(wire._serve);
    return wire;
  }

  final ServerSocket _server;
  final WireAnswer? Function(String request)? _answer;

  /// `METHOD target` of every request that arrived in full, in order,
  /// as written by the client.
  final requests = <String>[];

  /// The size of each request's body as it arrived, in the same order.
  final bodySizes = <int>[];

  String get address => 'http://127.0.0.1:${_server.port}';

  Future<void> close() => _server.close();

  Future<void> _serve(Socket socket) async {
    final received = BytesBuilder();
    try {
      await for (final chunk in socket) {
        received.add(chunk);
        final request = _completeRequest(received.toBytes());
        if (request == null) continue;
        requests.add(request.$1);
        bodySizes.add(request.$2);

        final answer = _answer?.call(request.$1);
        if (answer != null) {
          final body = answer.bytes;
          socket
            ..add(
              ascii.encode(
                'HTTP/1.1 ${answer.status} Stub\r\n'
                'content-type: application/json\r\n'
                'content-length: ${body.length}\r\n'
                'connection: close\r\n'
                '\r\n',
              ),
            )
            ..add(body);
          await socket.flush();
        }
        break;
      }
    } catch (_) {
      // The client went away first: there is no one left to answer.
    } finally {
      socket.destroy();
    }
  }

  /// `(METHOD target, body size)` once [bytes] hold a whole request,
  /// null while more is still to come.
  static (String, int)? _completeRequest(Uint8List bytes) {
    final headerEnd = _indexOf(bytes, const [13, 10, 13, 10]);
    if (headerEnd < 0) return null;
    final head = latin1.decode(bytes.sublist(0, headerEnd)).split('\r\n');
    final bodySize = bytes.length - headerEnd - 4;

    String? header(String name) {
      for (final line in head.skip(1)) {
        final colon = line.indexOf(':');
        if (colon > 0 && line.substring(0, colon).toLowerCase() == name) {
          return line.substring(colon + 1).trim();
        }
      }
      return null;
    }

    final length = int.tryParse(header('content-length') ?? '');
    if (length != null) {
      if (bodySize < length) return null;
    } else if ((header('transfer-encoding') ?? '').contains('chunked')) {
      // The last chunk is empty: "0\r\n\r\n".
      const end = [48, 13, 10, 13, 10];
      if (bytes.length < headerEnd + 4 + end.length) return null;
      for (var i = 0; i < end.length; i++) {
        if (bytes[bytes.length - end.length + i] != end[i]) return null;
      }
    }

    final requestLine = head.first.split(' ');
    return ('${requestLine[0]} ${requestLine[1]}', bodySize);
  }

  static int _indexOf(Uint8List bytes, List<int> pattern) {
    for (var i = 0; i + pattern.length <= bytes.length; i++) {
      var found = true;
      for (var j = 0; j < pattern.length; j++) {
        if (bytes[i + j] != pattern[j]) {
          found = false;
          break;
        }
      }
      if (found) return i;
    }
    return -1;
  }
}

/// What a [WireServer] answers with: a status and a JSON body.
class WireAnswer {
  WireAnswer.json(this.status, Map<String, dynamic> body)
      : bytes = utf8.encode(json.encode(body));

  /// An answer whose body is [bytes] as they are, text or not.
  WireAnswer.bytes(this.status, this.bytes);

  final int status;
  final List<int> bytes;
}
