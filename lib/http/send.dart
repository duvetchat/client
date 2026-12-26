import 'dart:async';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// How long a request may go without progress before it fails with a
/// [TimeoutException]: connecting, each piece of its body sent and each piece
/// of the answer received count as progress, so an upload that keeps moving
/// isn't cut short.
const defaultRequestTimeout = Duration(seconds: 20);

/// How long an answer may take that the API gives only once a slow step it
/// bounds itself is done, as the desktop app waits for it (`requestLimits` in
/// its `src/lib/api/api.ts`): a bucket checked, a transfer's buckets probed, a
/// file deleted from its storage or read from it (30 s each), or an email sent
/// (40 s).
const slowAnswer = Duration(seconds: 60);

// Bodies go out in pieces this big, so that progress, and the timeout, follow
// what the socket takes.
const _piece = 64 * 1024;

/// Sends [request] on [client] and reads the whole answer.
///
/// It fails with a [TimeoutException] when [timeout] passes without progress
/// ([answerTimeout] instead, where given, from the last of its body to the
/// start of the answer), and with an [http.RequestAbortedException] when
/// [abortTrigger] completes first; either way the request is aborted where
/// [client] supports it (the default one does). [onProgress] gets the bytes of
/// the body sent so far, and their total; [onReceiveProgress] the bytes of the
/// answer received so far, and its length, -1 when the answer doesn't say.
Future<http.Response> sendWithin(
  http.Client client,
  http.BaseRequest request, {
  required Duration timeout,
  Duration? answerTimeout,
  Future<void>? abortTrigger,
  void Function(int sent, int total)? onProgress,
  void Function(int received, int total)? onReceiveProgress,
}) async {
  // Completes with the reason the request stops early.
  final stop = Completer<Object>();
  void stopWith(Object reason) {
    if (!stop.isCompleted) stop.complete(reason);
  }

  final body = request.finalize();
  final total = request.contentLength ?? -1;
  var sent = 0;
  var answered = false;
  Timer? idle;
  var finished = false;
  void alive() {
    if (finished) return;
    idle?.cancel();
    final wait =
        sent >= total && !answered ? answerTimeout ?? timeout : timeout;
    idle = Timer(
        wait,
        () => stopWith(TimeoutException(
            'No progress on ${request.method} ${request.url.path} '
            'for ${wait.inMilliseconds} ms',
            wait)));
  }

  abortTrigger?.then((_) => stopWith(http.RequestAbortedException(request.url)),
      onError: (Object _) =>
          stopWith(http.RequestAbortedException(request.url)));

  final sending = _Sending(
      request,
      _inPieces(body, (bytes) {
        sent += bytes;
        alive();
        onProgress?.call(sent, total);
      }),
      stop.future);

  alive();
  try {
    return await Future.any([
      _exchange(client, sending, () {
        answered = true;
        alive();
      }, onReceiveProgress),
      stop.future.then<http.Response>((reason) => throw reason),
    ]);
  } on http.RequestAbortedException {
    // The client's own error for the abort: the reason is ours.
    if (stop.isCompleted) throw await stop.future;
    rethrow;
  } finally {
    finished = true;
    idle?.cancel();
  }
}

Future<http.Response> _exchange(http.Client client, http.BaseRequest request,
    void Function() alive, void Function(int, int)? onReceive) async {
  final response = await client.send(request);
  alive();
  final total = response.contentLength ?? -1;
  var received = 0;
  final bytes = await http.ByteStream(response.stream.map((chunk) {
    alive();
    received += chunk.length;
    onReceive?.call(received, total);
    return chunk;
  })).toBytes();
  return http.Response.bytes(bytes, response.statusCode,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase);
}

// [body] in pieces of at most [_piece] bytes, telling [sent] the size of each
// as it goes out. A piece is counted when the client takes it: while the socket
// is full the client pauses, and the pieces left wait.
Stream<List<int>> _inPieces(
        Stream<List<int>> body, void Function(int bytes) sent) =>
    body.transform(StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (chunk, sink) {
      for (var start = 0; start < chunk.length; start += _piece) {
        final end = min(start + _piece, chunk.length);
        sink.add(chunk is Uint8List
            ? Uint8List.sublistView(chunk, start, end)
            : chunk.sublist(start, end));
      }
    })).map((piece) {
      sent(piece.length);
      return piece;
    });

// A finalized request as it goes out: its body in pieces, and abortable.
final class _Sending extends http.BaseRequest with http.Abortable {
  _Sending(http.BaseRequest inner, this._body, this.abortTrigger)
      : super(inner.method, inner.url) {
    headers.addAll(inner.headers);
    contentLength = inner.contentLength;
    followRedirects = inner.followRedirects;
    maxRedirects = inner.maxRedirects;
    persistentConnection = inner.persistentConnection;
  }

  final Stream<List<int>> _body;

  @override
  final Future<void>? abortTrigger;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_body);
  }
}
