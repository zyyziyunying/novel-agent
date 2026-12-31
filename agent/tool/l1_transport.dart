part of 'openai_l1.dart';

// Local milestones, not a claim about bytes accepted by the provider.
// postUrl includes DNS, TCP and TLS. close includes sending buffered bytes.
enum _Phase {
  reserved,
  fixture,
  opening,
  writing,
  awaitingHeaders,
  readingBody,
  decodingUtf8,
  decodingJson,
  validatingEnvelope,
  validatingCount,
  validatingIdentity,
  metering,
  validatingCache,
  parsingDecision,
  complete,
}

// No exception messages, type names, OS messages, URLs, headers or payloads.
// Only application-controlled rejection codes may cross the journal boundary.
const _rejections = {
  'timeout',
  'cancelled',
  'closed',
  'wire',
  'http',
  'oversize',
  'envelope',
  'count',
  'identity',
  'usage',
  'cacheMode',
  'cacheTtl',
  'missingWrites',
  'providerError',
  'maxOutputTokens',
  'contentFilter',
  'incomplete',
  'responseStatus',
  'unexpectedDetails',
  'storage',
  'effort',
  'providerTools',
  'response',
  'refusal',
  'kind',
  'action',
  'noVisibleTokens',
  'secret',
  'readerScope',
  'unknownRun',
  'invalidCitation',
};

const _faults = {
  'timeout',
  'certificate',
  'handshake',
  'tls',
  'socket',
  'httpProtocol',
  'httpStatus',
  'bodyLimit',
  'utf8',
  'json',
  'envelope',
  'rejected',
  'invalidData',
  'storageError',
  'unexpected',
};

String _classify(Object error, _Phase phase) {
  if (error is TimeoutException ||
      error is Denied && error.reason == 'timeout') {
    return 'timeout';
  }
  return switch (error) {
    CertificateException() => 'certificate',
    HandshakeException() => 'handshake',
    TlsException() => 'tls',
    SocketException() => 'socket',
    HttpException() => 'httpProtocol',
    FileSystemException() => 'storageError',
    Denied(reason: 'http') => 'httpStatus',
    Denied(reason: 'oversize') => 'bodyLimit',
    Denied(reason: 'envelope') => 'envelope',
    Denied() => 'rejected',
    FormatException() when phase == _Phase.decodingUtf8 => 'utf8',
    FormatException() when phase == _Phase.decodingJson => 'json',
    FormatException() || TypeError() || StateError() => 'invalidData',
    _ => 'unexpected',
  };
}

final class _Transport {
  _Transport(this.book, this.row, this.elapsed);
  final _Book book;
  final Json row;
  final int Function() elapsed;
  final _marks = <String, int>{'reserved': 0};
  _Phase phase = _Phase.reserved;
  int bytes = 0;
  int? status;
  String? failure, link;
  bool? peerPersistent;
  bool sealed = false;

  Json get snapshot => {
    'phase': phase.name,
    'atMs': Map.of(_marks),
    'receivedBytes': bytes,
    'http': status,
    'fault': failure,
    if (book.plan['connectionPolicy'] != null) ...{
      'link': link,
      'peerPersistent': peerPersistent,
    },
  };

  void enter(_Phase next, {bool persist = false}) {
    if (sealed) throw const Denied('closed');
    phase = next;
    _marks[next.name] = elapsed();
    if (persist && book.cache != null && !book.stopped) {
      row['transport'] = snapshot;
      book.save();
    }
  }

  String fail(Object error) {
    failure = _classify(error, phase);
    if (error is Denied && _rejections.contains(error.reason)) {
      return error.reason;
    }
    return failure!;
  }
}

// Old journals do not contain these milestones and stay read-only.
void _verifyTransport(
  Json row, {
  required bool mock,
  required bool serial,
  Json? previous,
}) {
  final t = object(row['transport'], {
    'phase',
    'atMs',
    'receivedBytes',
    'http',
    'fault',
    if (serial) ...{'link', 'peerPersistent'},
  });
  final marks = t['atMs'] as Json;
  final finalState = row['state'] != 'unknown';
  final fault = t['fault'];
  final http = t['http'];
  final bytes = t['receivedBytes'];
  _require(
    marks.isNotEmpty &&
        marks.keys.first == 'reserved' &&
        marks['reserved'] == 0 &&
        marks.keys.last == t['phase'] &&
        bytes is int &&
        bytes >= 0 &&
        bytes <= 1048576 &&
        (http == null || http is int && http >= 100 && http <= 599) &&
        (fault == null || _faults.contains(fault)),
    'transport',
  );
  if (serial) {
    final link = t['link'];
    final prior = previous != null && previous['root'] == row['root']
        ? previous['transport']
        : null;
    _require(
      (marks.containsKey('writing')
              ? link == 'unknown' ||
                    (prior == null
                        ? link == 'first'
                        : link == 'changed' ||
                              link == 'same' && prior['peerPersistent'] == true)
              : link == null) &&
          (http == null
              ? t['peerPersistent'] == null
              : t['peerPersistent'] is bool),
      'transport',
    );
  }
  final fixture = marks.containsKey('fixture');
  final path = [
    _Phase.reserved,
    if (fixture)
      _Phase.fixture
    else ...[
      _Phase.opening,
      _Phase.writing,
      _Phase.awaitingHeaders,
      _Phase.readingBody,
      _Phase.decodingUtf8,
      _Phase.decodingJson,
      _Phase.validatingEnvelope,
    ],
    if (row['kind'] == 'count')
      _Phase.validatingCount
    else ...[
      _Phase.validatingIdentity,
      _Phase.metering,
      _Phase.validatingCache,
      _Phase.parsingDecision,
    ],
    _Phase.complete,
  ];
  _require((mock || !fixture) && marks.length <= path.length, 'transport');
  var ms = 0;
  for (final (i, e) in marks.entries.indexed) {
    _require(
      path[i].name == e.key && e.value is int && e.value >= ms,
      'transport',
    );
    ms = e.value;
  }
  if (fault != null) {
    _require(
      row['state'] == fault ||
          _rejections.contains(row['state']) &&
              _classify(
                    Denied(row['state']),
                    _Phase.values.byName(t['phase']),
                  ) ==
                  fault,
      'transport',
    );
  }
  _require(
    (http != null) == marks.containsKey('readingBody') &&
        (bytes == 0 || http == 200) &&
        (!finalState || row['elapsedMs'] >= ms && row['http'] == http) &&
        (row['state'] == 'ok') == (t['phase'] == 'complete') &&
        (fault != null) == (finalState && row['state'] != 'ok'),
    'transport',
  );
}
